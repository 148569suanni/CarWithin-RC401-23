#!/usr/bin/env python3
"""Offline analysis of the supplied KOVE Ethernet/IPv4/TCP captures.

Accepts PCAPNG or the observed 24-byte PCAP/DLT_USER2 wrapper + PCAPNG.
Reassembles each directional stream, checking gaps and conflicting retransmits.
Never connects to a cluster. JSON output omits endpoints and control values.
--extract-video explicitly writes PRIVATE unredacted H.264; keep it local.
This is intentionally scoped to these captures, not a general Wireshark replacement.
"""
from pathlib import Path
from typing import Any, Iterator
import argparse, collections, hashlib, json, socket, statistics, struct

ROOT = Path('analysis/kove450rr')
EXTRACT_VIDEO = False
TARGET = '192.168.13.1'

def options(b: bytes, endian: str = '<') -> Iterator[tuple[int, bytes]]:
    offset = 0
    while offset + 4 <= len(b):
        code, size = struct.unpack_from(endian+'HH', b, offset)
        offset += 4
        if code == 0: break
        if offset + size > len(b): raise ValueError('truncated option')
        yield code, b[offset:offset+size]
        offset += (size + 3) & ~3

def packets(path: Path) -> Iterator[tuple[float, bytes]]:
    data = path.read_bytes()
    # These captures have a classic PCAP global header with DLT_USER2, immediately
    # followed by a complete PCAPNG section, not classic per-packet records.
    if data[:4] == bytes.fromhex('d4c3b2a1') and data[24:28] == bytes.fromhex('0a0d0d0a'):
        data = data[24:]
    if data[:4] != bytes.fromhex('0a0d0d0a'):
        raise ValueError('Expected PCAPNG or the observed PCAP-wrapped PCAPNG')
    offset, interfaces, endian = 0, [], '<'
    while offset < len(data):
        if data[offset:offset+4] == bytes.fromhex('0a0d0d0a'):
            endian = '<' if data[offset+8:offset+12] == bytes.fromhex('4d3c2b1a') else '>'
            interfaces = []
        kind, size = struct.unpack_from(endian+'II', data, offset)
        assert size >= 12 and size % 4 == 0 and offset + size <= len(data)
        assert struct.unpack_from(endian+'I', data, offset+size-4)[0] == size
        body = data[offset+8:offset+size-4]
        if kind == 1:
            link, _, snap = struct.unpack_from(endian+'HHI', body)
            resolution, shift = 1e-6, 0
            for code, value in options(body[8:], endian):
                if code == 9: resolution = (2.0**-(value[0]&127)) if value[0]&128 else 10.0**-value[0]
                if code == 14: shift = struct.unpack(endian+'q', value)[0]
            interfaces.append((link, resolution, shift))
        elif kind == 6:
            interface, high, low, caplen, original = struct.unpack_from(endian+'IIIII', body)
            assert len(body) >= 20 + caplen and caplen == original
            link, resolution, shift = interfaces[interface]
            assert link == 1, 'only Ethernet used in these captures'
            yield ((high<<32)|low)*resolution+shift, body[20:20+caplen]
        offset += size
    assert offset == len(data)

def checksum(data: bytes) -> int:
    result = sum(int.from_bytes(data[i:i+4], 'little') for i in range(0,len(data),4))
    while result >> 16: result = (result & 65535)+(result >> 16)
    return result

def nal_units(data: bytes) -> list[bytes]:
    import re
    marks = list(re.finditer(b'\x00\x00(?:\x00)?\x01',data))
    return [data[m.end():marks[i+1].start() if i+1<len(marks) else len(data)] for i,m in enumerate(marks)]

def assemble(segments: list[tuple[int, bytes, float]]) -> tuple[bytes, list[tuple[int, int, float]], int]:
    if not segments: return b'', [], 0
    base = segments[0][0]
    ordered = sorted((((seq-base)&0xffffffff, b, ts) for seq,b,ts in segments),key=lambda v:v[0])
    out=bytearray(); spans=[]; retrans=0
    for offset,b,ts in ordered:
        assert offset <= len(out), ('TCP gap',offset,len(out))
        overlap=min(len(out)-offset,len(b))
        assert out[offset:offset+overlap] == b[:overlap], 'conflicting TCP retransmission'
        retrans+=overlap
        if overlap<len(b):
            spans.append((len(out),len(out)+len(b)-overlap,ts))
            out.extend(b[overlap:])
    return bytes(out),spans,retrans

def safe_json(body: bytes) -> dict[str, Any]:
    try: obj=json.loads(body)
    except Exception: return {'bytes':len(body),'json':False}
    if not isinstance(obj,dict): return {'json':True,'type':type(obj).__name__}
    safe={'keys':sorted(obj)}
    for key in ['fun','type','ack','ver','EYLINKheart']:
        v=obj.get(key)
        if key=='fun' and v in ['funSwitch','mirrorControl','closeHeart','active','heart','ota']: safe[key]=v
        elif isinstance(v,(int,float,bool)) and not isinstance(v,str): safe[key]=v
        elif key=='EYLINKheart' and v=='Mapheart': safe[key]=v
        elif key=='ver' and isinstance(v,str) and len(v)<20: safe[key]=v
    return safe

def frames(data: bytes, spans: list[tuple[int, int, float]], port: int, direction: str, label: str) -> list[dict[str, Any]]:
    offset=0; items=[]; video=bytearray()
    while offset<len(data):
        time=next((ts for a,b,ts in spans if a<=offset<b),0)
        event={'offset':offset,'time':time}
        if data[offset:offset+2]==b'OK':
            assert offset+13<=len(data)
            event.update(kind='OK',hex=data[offset:offset+13].hex(' '),values=struct.unpack_from('<HHHHBH',data,offset+2))
            size=13
        elif data[offset:offset+3] in [b'\xaa\xbb\xcc',b'\xaf\xbb\xcc']:
            assert offset+12<=len(data)
            func=data[offset+3]; seq,check,length=struct.unpack_from('<HHI',data,offset+4)
            assert length<=2*1024*1024 and offset+12+length<=len(data),(offset,func,length,len(data))
            body=data[offset+12:offset+12+length]; size=12+length
            event.update(kind='frame',magic=data[offset:offset+3].hex(),function=func,header4_u16=seq,header6_u16=check,length=length)
            if func==0 and port==11111 and direction=='tx':
                assert len(body)>=4
                au=body[4:]; units=nal_units(au)
                event.update(timestamp=struct.unpack_from('<I',body)[0],reference_checksum_matches=checksum(au)==check,nals=[u[0]&31 for u in units if u])
                event['parameter_sets']=[u.hex() for u in units if u and u[0]&31 in [7,8]]
                video.extend(au)
            elif func in [4,6]: event['body_hex']=body.hex(' ')
            elif func==15: event['json']=safe_json(body)
        elif data[offset:offset+2] in [b'EY',b'EH']:
            assert offset+10<=len(data)
            jlen,extra=struct.unpack_from('>II',data,offset+2)
            assert jlen<=65536 and extra<=2*1024*1024 and offset+10+jlen+extra<=len(data)
            size=10+jlen+extra
            event.update(kind=data[offset:offset+2].decode(),json_length=jlen,extra_length=extra,json=safe_json(data[offset+10:offset+10+jlen]))
        else:
            event.update(kind='unknown',remaining=len(data)-offset,reason='unrecognized framing; payload omitted')
            items.append(event);break
        items.append(event);offset+=size
    if video and EXTRACT_VIDEO: (ROOT/(label+'.h264')).write_bytes(video)
    return items

def analyze(path: Path) -> dict[str, Any]:
    flows={}; count=0; start=None
    for ts,packet in packets(path):
        count+=1
        if len(packet)<34 or packet[12:14]!=b'\x08\x00':continue
        ip=packet[14:]; ihl=(ip[0]&15)*4
        if ip[9]!=6:continue
        src=socket.inet_ntoa(ip[12:16]); dst=socket.inet_ntoa(ip[16:20])
        if TARGET not in [src,dst]:continue
        total=struct.unpack_from('>H',ip,2)[0]; assert len(ip)>=total
        assert struct.unpack_from('>H',ip,6)[0]&0x3fff==0,'IP fragmentation unsupported'
        tcp=ip[ihl:total]; sport,dport,seq,ack=struct.unpack_from('>HHII',tcp)
        port=sport if src==TARGET else dport
        if port not in [11111,11112,11113]:continue
        phoneport=dport if src==TARGET else sport
        phone=dst if src==TARGET else src
        key=(phone,phoneport,port); direction='rx' if src==TARGET else 'tx'
        flow=flows.setdefault(key,{'segments':{'tx':[],'rx':[]},'tcp_events':[],'start':ts})
        flags=tcp[13]; payload=tcp[(tcp[12]>>4)*4:]
        if flags&7: flow['tcp_events'].append({'time':ts,'direction':direction,'flags':flags&7})
        if payload: flow['segments'][direction].append(((seq+(1 if flags&2 else 0))&0xffffffff,payload,ts))
        start=ts if start is None else min(start,ts)
    report={'file':path.name,'sha256':hashlib.sha256(path.read_bytes()).hexdigest(),'packets':count,'pcapng_offset':24 if path.read_bytes()[24:28] == bytes.fromhex('0a0d0d0a') else 0,'flows':[]}
    for num,(key,flow) in enumerate(flows.items()):
        # Relative times and numbered flows; never export device or account identifiers.
        detail={'flow':num,'port':key[2],'start':flow['start']-start,'tcp_events':[{**e,'time':e['time']-start} for e in flow['tcp_events']]}
        for direction in ['tx','rx']:
            raw,spans,retrans=assemble(flow['segments'][direction])
            items=frames(raw,spans,key[2],direction,f'{path.stem}-flow{num}-{direction}')
            for item in items:item['time']-=start
            detail[direction]={'bytes':len(raw),'retransmitted_bytes':retrans,'frames':items}
        detail['start_observed'] = any(e['flags'] & 2 for e in flow['tcp_events'])
        detail['end_observed'] = any(e['flags'] & 5 for e in flow['tcp_events'])
        report['flows'].append(detail)
    (ROOT/(path.stem+'-analysis.json')).write_text(json.dumps(report,indent=2)+'\n')
    summary=[]
    for f in report['flows']:
        row={k:f[k] for k in ['flow','port','start','start_observed','end_observed']}
        for d in ['tx','rx']:
            items=f[d]['frames']
            videos=[x for x in items if x.get('function')==0]
            pictures=[x for x in videos if any(n in (1,5) for n in x['nals'])]
            periodic=[x for x in items if x.get('function')==6]
            row[d]={'bytes':f[d]['bytes'],'retransmitted_bytes':f[d]['retransmitted_bytes'],
                'types':dict(collections.Counter(str(x.get('function',x['kind'])) for x in items)),
                'ok':[x for x in items if x['kind']=='OK'],
                'starts':[x for x in items if x.get('function')==4]}
            if periodic:
                row[d]['periodic_bodies']=dict(collections.Counter(x['body_hex'] for x in periodic))
            if videos:
                row[d]['video']={'packets':len(videos),'pictures':len(pictures),
                    'all_header4_7_zero':all(x['header4_u16']==x['header6_u16']==0 for x in videos),
                    'nal_counts':dict(collections.Counter(n for x in videos for n in x['nals']))}
                if len(pictures)>1:
                    seconds=pictures[-1]['time']-pictures[0]['time']
                    row[d]['video'].update(picture_fps=(len(pictures)-1)/seconds,
                        mean_payload_bps=sum(x['length']-4 for x in videos)*8/seconds,
                        timestamp_step_ms_median=statistics.median((b['timestamp']-a['timestamp'])%2**32 for a,b in zip(pictures,pictures[1:])))
        summary.append(row)
    return {'file':path.name,'sha256':report['sha256'],'packets':count,'flows':summary}

if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('captures',nargs='+',type=Path)
    parser.add_argument('--out',type=Path,default=ROOT)
    parser.add_argument('--extract-video',action='store_true',help='Write PRIVATE H264 video locally (off by default)')
    args=parser.parse_args()
    ROOT=args.out
    ROOT.mkdir(parents=True,exist_ok=True,mode=0o700)
    EXTRACT_VIDEO=args.extract_video
    summary=[analyze(path.expanduser()) for path in args.captures]
    (ROOT/'summary.json').write_text(json.dumps(summary,indent=2)+'\n')
    print(json.dumps(summary,indent=2))
