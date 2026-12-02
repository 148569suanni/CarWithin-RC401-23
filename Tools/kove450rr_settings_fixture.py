"""Compile the controller's actual persistence code on macOS without loading UIKit.
Only UI field storage and the UserDefaults suite are substituted.
"""
from pathlib import Path
import sys

root, dest = map(Path, sys.argv[1:])
source = (root / 'App/ReceiverViewController.swift').read_text()


def member(signature):
    begin = source.index('    ' + signature)
    # All members in this controller end with a closing brace at member indentation.
    if '\n' not in source[begin:source.index('}', begin)]:
        return source[begin:source.index('}', begin) + 1]
    end = source.index('\n    }', begin) + len('\n    }')
    return source[begin:end]


def between(first, following):
    begin = source.index(first)
    return source[begin:source.index(following, begin)]


switch = member('@objc private func headUnitOutputChanged()')
if not (switch.index('saveMotorcycleAddress()') < switch.index('loadMotorcycleAddress()')
        < switch.index('saveHeadUnitOutput()')):
    raise ValueError('recheck settings switch path')
brands = between('        let brands: [(String, [HeadUnitOutput])]', '        headUnitOutput.groups')
restore = between('        let savedOutput = defaults.object(forKey: "headUnitOutputV2")',
                  '        headUnitOutput.addTarget')
save_id = next(line for line in source.splitlines() if '"headUnitOutputV2"' in line and '.set(' in line)
methods = '\n'.join(member(s) for s in (
    'private enum HeadUnitOutput: Int', 'private var outputMode: HeadUnitOutput',
    'private var motorcycleAddressKey:', 'private func loadMotorcycleAddress()',
    '@objc private func saveMotorcycleAddress()'))
# Other tests in this binary supply MotorcycleProfile and the actual display profile.
prefix = '''
import Foundation
enum NinebotOutput { enum Mode { case fiveInch, sevenInch, fourThreeInch } }
final class KoveSettingsFixture {
    final class Field { var text: String?; var selectedSegmentIndex = 0 }
    let defaults: UserDefaults
    init(defaults: UserDefaults) { self.defaults = defaults }
    let headUnitOutput = Field(), motorcycleAddressField = Field()
    let eryaVideoPortField = Field(), eryaControlPortField = Field()
    var motorcycleLoadedAddressKey: String?
    func updateMotorcycleStatus(_ message: String) {}
'''
code = prefix + methods + '\n    func restore() {\n' + restore + '    }\n'
code += '    func persistSelection() {\n' + save_id + '\n    }\n'
code += '    func checkBrands() {\n' + brands + '''
        let kove = brands.filter { $0.1.contains(.kove450RRManIsland2) }
        precondition(kove.count == 1 && kove[0].0 == CWL("凯越") && kove[0].1.contains(.koveInstrument))
        precondition(brands.filter { $0.1.contains(.sundiroNS125LA) }.first?.0 == CWL("本田"))
        precondition(brands.filter { $0.1.contains(.zxmoto25) }.first?.0 == CWL("张雪"))
        for (mode, brand) in [(HeadUnitOutput.ns150gx25, CWL("本田")),
                              (.zongshenRT150E, CWL("赛科龙")), (.zeehoAE5i, CWL("极核"))] {
            let matches = brands.filter { $0.1.contains(mode) }
            precondition(matches.count == 1 && matches[0].0 == brand)
        }
    }
    func verify() {
        let known: [HeadUnitOutput] = [.browser, .carLife, .airPlay, .tailing, .ninebot, .zeeho, .ninebotSeven,
            .ninebot43, .zeehoSEPlus, .zeehoAE2, .cfmoto5, .cfmoto62, .cfmoto700MT, .cfmoto800MT, .cfmoto675SRR,
            .benelliTRK, .vogeDS800X, .zontes368E, .zontes368G, .zontes703RR, .qjSRT550, .kove625X, .moriniXCape1200,
            .kove450Rally, .kove800X, .shouqu, .zeehoAE4i, .koveInstrument, .zxmoto25, .zxmoto26, .ns150la,
            .sundiroNS125LA, .ns150gx25, .zongshenRT150E, .zeehoAE5i, .kove450RRManIsland2]
        for (id, expected) in known.enumerated() {
            defaults.set(id, forKey: "headUnitOutputV2")
            restore()
            precondition(outputMode == expected && expected.rawValue == id)
            persistSelection()
            precondition(defaults.integer(forKey: "headUnitOutputV2") == id)
            precondition(HeadUnitOutput.menuOrder.filter { $0 == expected }.count == 1)
        }
        checkBrands()
        precondition(HeadUnitOutput.ns150gx25.motorcycleProfile == .ns150gx25)
        precondition(HeadUnitOutput.zongshenRT150E.motorcycleProfile == .zongshenRT150E)
        precondition(HeadUnitOutput.zeehoAE5i.zeehoProfile == .zeehoAE5i)
        func select(_ mode: HeadUnitOutput) {
            headUnitOutput.selectedSegmentIndex = mode.menuIndex
            if motorcycleLoadedAddressKey != nil { saveMotorcycleAddress() }
            loadMotorcycleAddress()
            persistSelection()
        }
        select(.koveInstrument)
        motorcycleAddressField.text = "192.0.2.11"; eryaVideoPortField.text = "12011"; eryaControlPortField.text = "12013"
        select(.kove450RRManIsland2)
        precondition(motorcycleAddressField.text == "192.168.13.1" && eryaVideoPortField.text == "11111" && eryaControlPortField.text == "11113")
        motorcycleAddressField.text = "192.0.2.22"; eryaVideoPortField.text = "13011"; eryaControlPortField.text = "13013"
        select(.koveInstrument)
        precondition(motorcycleAddressField.text == "192.0.2.11" && eryaVideoPortField.text == "12011" && eryaControlPortField.text == "12013")
        select(.kove450RRManIsland2)
        let next = KoveSettingsFixture(defaults: defaults)
        next.restore(); next.loadMotorcycleAddress()
        precondition(next.outputMode == .kove450RRManIsland2 && next.motorcycleAddressField.text == "192.0.2.22")
        precondition(next.eryaVideoPortField.text == "13011" && next.eryaControlPortField.text == "13013")
        // Old test builds used both IDs. Even with saved 450RR settings, restore their upstream owners.
        defaults.set("192.0.2.32", forKey: "motorcycleIP-" + MotorcycleProfile.ns150gx25.rawValue)
        for (oldID, owner) in [(28, HeadUnitOutput.zxmoto25), (32, .ns150gx25)] {
            defaults.set(oldID, forKey: "headUnitOutputV2")
            next.restore(); next.loadMotorcycleAddress()
            precondition(next.outputMode == owner && defaults.integer(forKey: "headUnitOutputV2") == oldID)
            if owner == .ns150gx25 { precondition(next.motorcycleAddressField.text == "192.0.2.32") }
        }
        select(.kove450RRManIsland2)
        precondition(defaults.integer(forKey: "headUnitOutputV2") == 35 && motorcycleAddressField.text == "192.0.2.22")
        precondition(eryaVideoPortField.text == "13011" && eryaControlPortField.text == "13013")
        defaults.set(9999, forKey: "headUnitOutputV2"); defaults.set(1, forKey: "headUnitOutput")
        restore(); precondition(outputMode == .carLife)
    }
}
func verifyKoveSettings() {
    let suite = "CarWithin.settings-smoke." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    KoveSettingsFixture(defaults: defaults).verify()
    print("PASS settings: upstream IDs 0...34, legacy 28/32 restore ZX25/NS150GX, KOVE 35, brand menus, independent IP/ports and restart")
}
'''
dest.write_text(code.replace('@objc private', 'private').replace('UserDefaults.standard', 'defaults'))
