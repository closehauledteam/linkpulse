import Foundation
import SystemConfiguration

func testDeviceDiscovery() {
    let ethernet = kSCNetworkInterfaceTypeEthernet as String
    let wireless = kSCNetworkInterfaceTypeIEEE80211 as String
    func kind(_ device: String, _ alias: String?, _ port: String?, _ type: String? = nil,
              coreWiFi: Bool = false) -> ChannelKind {
        NetworkDiscovery.classifyInterface(interfaceName: device, serviceName: alias,
                                           hardwarePort: port, interfaceType: type, isCoreWiFi: coreWiFi)
    }

    expect(kind("en0", "Wi-Fi", "Ethernet", ethernet) == .ethernet &&
           kind("en0", nil, nil) == .ethernet, "An Ethernet interface can occupy en0")
    expect(kind("en17", "iPhone USB", "Airport", wireless) == .wifi &&
           kind("en12", "My modem", nil, coreWiFi: true) == .wifi,
           "SystemConfiguration or CoreWLAN can locate a renamed non-default Wi-Fi interface")
    expect(kind("en4", "iPhone USB", "Wi-Fi") == .wifi &&
           kind("en7", "iPhone USB", "USB 10/100/1000 LAN", ethernet) == .ethernet,
           "Renaming another service to a phone name cannot turn it into a USB phone")
    expect(kind("en14", "Wi-Fi", "iPhone USB", ethernet) == .iphoneUSB &&
           kind("en0", "Рабочий канал", "iPad USB", ethernet) == .iphoneUSB &&
           kind("en22", nil, "iPhone USB") == .iphoneUSB,
           "An Apple USB modem is independent of the chosen service name and BSD number")
    expect(kind("en9", "iPhone USB", "Android RNDIS", ethernet) == .androidUSB &&
           kind("en3", "Wi-Fi", "Bluetooth PAN") == .bluetooth,
           "Port metadata wins over a conflicting user alias")

    let home = NetworkServiceEntry(index: 1, name: "Офис", hardwarePort: "Wi-Fi", device: "en12",
                                   isEnabled: true, interfaceType: wireless)
    let modem = NetworkServiceEntry(index: 2, name: "Accès mobile", hardwarePort: "iPhone USB", device: "en17",
                                    isEnabled: true, interfaceType: ethernet)
    let disabled = NetworkServiceEntry(index: 3, name: "Inactive", hardwarePort: "", device: "", isEnabled: false)
    let old = NetworkServiceEntry(index: 1, name: "Accès mobile USB", hardwarePort: "", device: "en17", isEnabled: true)
    let services = [home, modem, disabled]
    let compatible = NetworkDiscovery.discoveryServices(system: services, legacy: [old])
    expect(compatible.map(\.name) == services.map(\.name) && compatible.map(\.isEnabled) == [true, true, false],
           "An incomplete text list does not remove devices or change service order")
    expect(compatible[1].discoveryName == old.name && compatible[1].hardwarePort == modem.hardwarePort &&
           compatible[1].name == modem.name, "The legacy label is isolated from hardware and routing names")
    let linked = makeChannel(iface: modem.device, service: compatible[1].discoveryName, kind: .iphoneUSB, isActive: false)
    let chosen = BackupTarget.device("svc:" + old.name)
    expect(chosen.matches(linked) && BackupTarget.device("usb:iphone").matches(linked),
           "A selected named service and the iPhone family resolve to the same USB device")
    let unavailable = NetworkDiscovery.discoveryServices(system: services, legacy: [], previous: compatible)
    let refreshed = makeChannel(iface: modem.device, service: unavailable[1].discoveryName, kind: .iphoneUSB, isActive: false)
    expect(chosen.matches(refreshed), "A failed legacy query leaves the chosen service eligible")
    expect(NetworkDiscovery.discoveryServices(system: services, legacy: []) == services,
           "SystemConfiguration alone is sufficient on a fresh launch")
    expect(NetworkDiscovery.discoveryServices(system: nil, legacy: [old]) == [old],
           "Legacy discovery remains available if SystemConfiguration cannot provide a full snapshot")
    let renamed = NetworkServiceEntry(index: 2, name: "Other", hardwarePort: modem.hardwarePort,
                                     device: modem.device, isEnabled: true, interfaceType: ethernet)
    expect(NetworkDiscovery.discoveryServices(system: [renamed], legacy: [], previous: compatible) == [renamed],
           "A previously cached alias does not follow another service using the same BSD device")
    expect(NetworkDiscovery.discoveryServices(system: services, legacy: [old, renamed]) == services &&
           NetworkDiscovery.discoveryServices(system: services + [renamed], legacy: [old]) == services + [renamed],
           "Never guess which of two services owns a legacy label")
    let conflict = NetworkServiceEntry(index: 4, name: old.name, hardwarePort: "Ethernet",
                                      device: "en61", isEnabled: true)
    expect(NetworkDiscovery.discoveryServices(system: services + [conflict], legacy: [old]) == services + [conflict],
           "A legacy label cannot shadow a different configured service")
}
