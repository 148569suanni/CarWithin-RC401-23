package com.example.carwithin;

import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.InterfaceAddress;
import java.net.NetworkInterface;
import java.net.Socket;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Enumeration;
import java.util.List;
import java.util.concurrent.Callable;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;

/**
 * Phone-hotspot receiver: the dash joins OUR hotspot instead of offering its own.
 *
 * <p>The EasyConn/PXC session itself is unchanged — {@link TailingConnection} still binds
 * 10922/10921/10920 on the local address and wakes the instrument on TCP 10930. What changes is
 * that the local address now belongs to the hotspot interface, and the instrument's address is not
 * the gateway but one of the joined clients, so it has to be discovered first.
 */
final class HotspotReceiver {
    private HotspotReceiver() {}

    /** One usable local address on a hotspot-like interface. */
    static final class Ap {
        final NetworkInterface iface;
        final Inet4Address address;

        Ap(NetworkInterface iface, Inet4Address address) {
            this.iface = iface;
            this.address = address;
        }

        String label() {
            return iface.getName() + " " + address.getHostAddress();
        }

        String prefix() {
            byte[] a = address.getAddress();
            return (a[0] & 0xFF) + "." + (a[1] & 0xFF) + "." + (a[2] & 0xFF) + ".";
        }
    }

    private static boolean hotspotName(String name) {
        String n = name.toLowerCase();
        return n.startsWith("ap") || n.startsWith("swlan") || n.startsWith("softap")
            || n.startsWith("wlan1") || n.startsWith("wlan2") || n.startsWith("wlan3")
            || n.startsWith("rndis") || n.startsWith("eth0") || n.startsWith("wifi");
    }

    /** Cellular data (rmnet_data5, ccmni0, …) is never the hotspot: never scan it. */
    private static boolean mobileName(String name) {
        String n = name.toLowerCase();
        return n.startsWith("rmnet") || n.startsWith("ccmni") || n.startsWith("pdp")
            || n.startsWith("clat") || n.startsWith("dummy") || n.startsWith("ip6tnl")
            || n.startsWith("tun") || n.startsWith("ppp");
    }

    private static boolean privateV4(Inet4Address a) {
        byte[] b = a.getAddress();
        int o1 = b[0] & 0xFF, o2 = b[1] & 0xFF;
        return o1 == 10 || (o1 == 172 && o2 >= 16 && o2 <= 31) || (o1 == 192 && o2 == 168);
    }

    /**
     * Every private IPv4 address that is not the station Wi-Fi address this app is already using.
     * Hotspot interfaces are listed first.
     */
    static List<Ap> candidates(String stationAddress) {
        List<Ap> hotspot = new ArrayList<>();
        List<Ap> other = new ArrayList<>();
        try {
            Enumeration<NetworkInterface> all = NetworkInterface.getNetworkInterfaces();
            while (all != null && all.hasMoreElements()) {
                NetworkInterface ni = all.nextElement();
                if (ni == null || !ni.isUp() || ni.isLoopback()) continue;
                String name = ni.getName() == null ? "" : ni.getName();
                if (mobileName(name)) continue;
                for (InterfaceAddress ia : ni.getInterfaceAddresses()) {
                    if (!(ia.getAddress() instanceof Inet4Address)) continue;
                    Inet4Address v4 = (Inet4Address) ia.getAddress();
                    if (!privateV4(v4)) continue;
                    String host = v4.getHostAddress();
                    if (stationAddress != null && stationAddress.equals(host)) continue;
                    Ap ap = new Ap(ni, v4);
                    if (hotspotName(name)) hotspot.add(ap); else other.add(ap);
                }
            }
        } catch (Exception ignored) {
        }
        hotspot.addAll(other);
        return hotspot;
    }

    /**
     * TCP-connect every host of the /24 on {@code port}; the first acceptance is the instrument.
     * Runs in parallel because the scan is 253 hosts and the user is waiting with the engine on.
     */
    static Inet4Address scan(Ap ap, int port, int timeoutMs, Log log) {
        String prefix = ap.prefix();
        final String self = ap.address.getHostAddress();
        ExecutorService pool = Executors.newFixedThreadPool(32);
        List<Callable<Inet4Address>> tasks = new ArrayList<>();
        for (int i = 1; i <= 254; i++) {
            final String host = prefix + i;
            // Never probe our own address: an earlier listenProbe socket or a stale session on
            // 10930 would answer and look exactly like an instrument.
            if (host.equals(self)) continue;
            tasks.add(() -> {
                try (Socket s = new Socket()) {
                    s.connect(new InetSocketAddress(host, port), timeoutMs);
                    return (Inet4Address) s.getInetAddress();
                } catch (Exception e) {
                    return null;
                }
            });
        }
        try {
            List<Future<Inet4Address>> results = pool.invokeAll(tasks, Math.max(4000, timeoutMs * 4L), TimeUnit.MILLISECONDS);
            for (Future<Inet4Address> f : results) {
                if (f.isCancelled()) continue;
                try {
                    Inet4Address hit = f.get();
                    if (hit != null) {
                        pool.shutdownNow();
                        return hit;
                    }
                } catch (Exception ignored) {
                }
            }
            return null;
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return null;
        } finally {
            pool.shutdownNow();
        }
    }

    interface Log {
        void line(String message);
    }

    /**
     * Fallback when nothing answers on 10930: some dash builds connect INTO the phone instead of
     * offering their own wake port. Bind it for a moment and report whoever shows up.
     */
    static Inet4Address listenProbe(Ap ap, int port, int seconds, Log log) {
        java.net.ServerSocket server = null;
        try {
            server = new java.net.ServerSocket();
            server.setReuseAddress(true);
            server.bind(new InetSocketAddress(ap.address, port));
            server.setSoTimeout(Math.max(1000, seconds * 1000));
            log.line("已在 " + ap.address.getHostAddress() + ":" + port + " 监听 " + seconds + " 秒，等仪表主动连入…");
            try (Socket s = server.accept()) {
                Inet4Address from = (Inet4Address) s.getInetAddress();
                log.line("收到来自 " + from.getHostAddress() + " 的连接");
                return from;
            }
        } catch (Exception e) {
            log.line("监听 " + port + " 失败：" + e.getMessage());
            return null;
        } finally {
            if (server != null) try { server.close(); } catch (Exception ignored) {}
        }
    }
}
