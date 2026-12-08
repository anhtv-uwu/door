import CoreBluetooth
import CoreNFC
import Flutter
import LocalAuthentication
import Security
import UIKit

// iOS counterparts of the Android bridges in
// android/.../BleBridge.kt, VaultBridge.kt and SystemBridge.kt.
// Same channel names, method names, event shapes and error codes, so
// lib/platform/*.dart is identical on both platforms. Differences:
//  * device ids are CBPeripheral UUIDs — iOS never exposes MACs;
//  * `enable` cannot turn Bluetooth on (returns false);
//  * the vault is device-only Keychain instead of Android Keystore.

// MARK: - BLE bridge ("ourlock/ble", events "ourlock/ble/events")

private let lockServiceUuid = CBUUID(string: "5c3a1523-897e-45e1-b016-007107c96df6")

final class BleBridge: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
  private var central: CBCentralManager!
  private var sink: FlutterEventSink?
  private var seen: [UUID: CBPeripheral] = [:]
  private var links: [UUID: Link] = [:]
  private var pendingPermission: FlutterResult?

  override init() {
    super.init()
    // Creating the manager is lazy about prompting: iOS asks for
    // Bluetooth permission on first use (state/scan call).
    central = CBCentralManager(delegate: self, queue: .main)
  }

  func register(messenger: FlutterBinaryMessenger) {
    FlutterMethodChannel(name: "ourlock/ble", binaryMessenger: messenger)
      .setMethodCallHandler(handle)
    FlutterEventChannel(name: "ourlock/ble/events", binaryMessenger: messenger)
      .setStreamHandler(StreamHandlerBox { [weak self] sink in self?.sink = sink })
  }

  private func state() -> String {
    switch central.state {
    case .poweredOn: return "on"
    case .poweredOff, .resetting, .unknown: return "off"
    case .unauthorized: return "unauthorized"
    case .unsupported: return "unsupported"
    @unknown default: return "off"
    }
  }

  private func emit(_ event: [String: Any?]) {
    sink?(event)
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "state":
      result(state())
    case "requestPermission":
      if pendingPermission != nil {
        result(state())
        return
      }
      // Reading state after the manager exists triggers the system
      // prompt when authorization is undetermined; answer on update.
      if CBManager.authorization == .notDetermined {
        pendingPermission = result
        _ = central.state
      } else {
        result(state())
      }
    case "enable":
      result(false)  // iOS apps cannot enable Bluetooth.
    case "startScan":
      guard state() == "on" else {
        result(FlutterError(code: state(), message: "Bluetooth not ready", details: nil))
        return
      }
      central.scanForPeripherals(
        withServices: nil,
        options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
      )
      result(nil)
    case "stopScan":
      central.stopScan()
      result(nil)
    case "connect":
      connect(args: args, result: result)
    case "enableNotifications":
      withLink(args: args, result: result) { $0.enableNotify(args: args, result: result) }
    case "write":
      withLink(args: args, result: result) { $0.write(args: args, result: result) }
    case "disconnect":
      if let id = uuid(args) { links[id]?.close(central: central) }
      result(nil)
    case "knownName":
      if let id = uuid(args), let p = seen[id] ?? links[id]?.peripheral {
        result(p.name)
      } else {
        result(nil)
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func uuid(_ args: [String: Any]) -> UUID? {
    guard let raw = args["id"] as? String else { return nil }
    return UUID(uuidString: raw)
  }

  private func withLink(
    args: [String: Any],
    result: @escaping FlutterResult,
    body: (Link) -> Void
  ) {
    guard let id = uuid(args), let link = links[id], link.ready else {
      result(FlutterError(code: "disconnected", message: "not connected", details: nil))
      return
    }
    body(link)
  }

  private func connect(args: [String: Any], result: @escaping FlutterResult) {
    guard state() == "on" else {
      result(FlutterError(code: state(), message: "Bluetooth not ready", details: nil))
      return
    }
    guard let id = uuid(args) else {
      result(FlutterError(code: "not_found", message: "invalid device id", details: nil))
      return
    }
    let peripheral = seen[id] ?? central.retrievePeripherals(withIdentifiers: [id]).first
    guard let peripheral else {
      result(FlutterError(code: "not_found", message: "device not seen", details: nil))
      return
    }
    links[id]?.close(central: central)
    let link = Link(peripheral: peripheral, bridge: self)
    links[id] = link
    link.open(
      central: central,
      timeoutMs: (args["timeoutMs"] as? NSNumber)?.doubleValue ?? 12000,
      result: result
    )
  }

  // CBCentralManagerDelegate

  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    if central.state == .poweredOff || central.state == .unauthorized {
      central.stopScan()
      for link in links.values { link.drop(code: "off", central: central) }
      links.removeAll()
    }
    emit(["event": "state", "state": state()])
    if let pending = pendingPermission {
      pendingPermission = nil
      pending(state())
    }
  }

  func centralManager(
    _ central: CBCentralManager,
    didDiscover peripheral: CBPeripheral,
    advertisementData: [String: Any],
    rssi RSSI: NSNumber
  ) {
    seen[peripheral.identifier] = peripheral
    let uuids = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
    let mfr = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
    emit([
      "event": "scan",
      "id": peripheral.identifier.uuidString,
      "name": (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
        ?? peripheral.name ?? "Smart lock",
      "rssi": RSSI.intValue,
      "serviceUuids": uuids.map { $0.uuidString.lowercased() },
      "manufacturerData": mfr.map { FlutterStandardTypedData(bytes: $0) } as Any?,
    ])
  }

  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    links[peripheral.identifier]?.didConnect()
  }

  func centralManager(
    _ central: CBCentralManager,
    didFailToConnect peripheral: CBPeripheral,
    error: Error?
  ) {
    links[peripheral.identifier]?.drop(code: "connect_failed", central: central)
    links[peripheral.identifier] = nil
  }

  func centralManager(
    _ central: CBCentralManager,
    didDisconnectPeripheral peripheral: CBPeripheral,
    error: Error?
  ) {
    let link = links[peripheral.identifier]
    links[peripheral.identifier] = nil
    link?.didDisconnect()
  }

  // CBPeripheralDelegate forwards to the owning Link.

  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    links[peripheral.identifier]?.didDiscoverServices(error: error)
  }

  func peripheral(
    _ peripheral: CBPeripheral,
    didDiscoverCharacteristicsFor service: CBService,
    error: Error?
  ) {
    links[peripheral.identifier]?.didDiscoverCharacteristics(error: error)
  }

  func peripheral(
    _ peripheral: CBPeripheral,
    didUpdateNotificationStateFor characteristic: CBCharacteristic,
    error: Error?
  ) {
    links[peripheral.identifier]?.didUpdateNotificationState(error: error)
  }

  func peripheral(
    _ peripheral: CBPeripheral,
    didWriteValueFor characteristic: CBCharacteristic,
    error: Error?
  ) {
    links[peripheral.identifier]?.didWrite(error: error)
  }

  func peripheral(
    _ peripheral: CBPeripheral,
    didUpdateValueFor characteristic: CBCharacteristic,
    error: Error?
  ) {
    guard let value = characteristic.value else { return }
    emit([
      "event": "notify",
      "id": peripheral.identifier.uuidString,
      "characteristic": characteristic.uuid.uuidString.lowercased(),
      "value": FlutterStandardTypedData(bytes: value),
    ])
  }

  /// One GATT connection. Exactly one call may be pending at a time,
  /// mirroring the Android bridge (Dart awaits every write).
  final class Link {
    let peripheral: CBPeripheral
    weak var bridge: BleBridge?
    private(set) var ready = false
    private var closed = false
    private var pending: FlutterResult?
    private var timeoutItem: DispatchWorkItem?
    private var characteristics: [String: CBCharacteristic] = [:]

    init(peripheral: CBPeripheral, bridge: BleBridge) {
      self.peripheral = peripheral
      self.bridge = bridge
      peripheral.delegate = bridge
    }

    func open(central: CBCentralManager, timeoutMs: Double, result: @escaping FlutterResult) {
      begin(result, timeoutMs: timeoutMs, central: central)
      central.connect(peripheral, options: nil)
    }

    func didConnect() {
      peripheral.discoverServices([lockServiceUuid])
    }

    func didDiscoverServices(error: Error?) {
      guard error == nil, let service = peripheral.services?.first else {
        drop(code: "no_service", central: nil)
        return
      }
      peripheral.discoverCharacteristics(nil, for: service)
    }

    func didDiscoverCharacteristics(error: Error?) {
      guard error == nil,
        let chars = peripheral.services?.first?.characteristics, !chars.isEmpty
      else {
        drop(code: "no_service", central: nil)
        return
      }
      for c in chars { characteristics[c.uuid.uuidString.lowercased()] = c }
      ready = true
      // ATT MTU ≈ max write payload + 3 header bytes.
      let mtu = peripheral.maximumWriteValueLength(for: .withResponse) + 3
      finish { $0(["mtu": mtu]) }
    }

    func enableNotify(args: [String: Any], result: @escaping FlutterResult) {
      guard let c = characteristic(args) else {
        result(FlutterError(code: "no_service", message: "characteristic missing", details: nil))
        return
      }
      guard pending == nil else {
        result(FlutterError(code: "busy", message: "operation in progress", details: nil))
        return
      }
      begin(result, timeoutMs: 6000, central: nil)
      peripheral.setNotifyValue(true, for: c)
    }

    func didUpdateNotificationState(error: Error?) {
      if let error {
        finish { $0(FlutterError(code: "gatt_error", message: error.localizedDescription, details: nil)) }
      } else {
        finish { $0(nil) }
      }
    }

    func write(args: [String: Any], result: @escaping FlutterResult) {
      guard let c = characteristic(args) else {
        result(FlutterError(code: "no_service", message: "characteristic missing", details: nil))
        return
      }
      guard pending == nil else {
        result(FlutterError(code: "busy", message: "operation in progress", details: nil))
        return
      }
      let data = (args["value"] as? FlutterStandardTypedData)?.data ?? Data()
      begin(result, timeoutMs: 6000, central: nil)
      peripheral.writeValue(data, for: c, type: .withResponse)
    }

    func didWrite(error: Error?) {
      if let error {
        finish { $0(FlutterError(code: "gatt_error", message: error.localizedDescription, details: nil)) }
      } else {
        finish { $0(nil) }
      }
    }

    func didDisconnect() {
      guard !closed else { return }
      closed = true
      finish {
        $0(FlutterError(code: "disconnected", message: "link lost", details: nil))
      }
      bridge?.emit([
        "event": "disconnected",
        "id": peripheral.identifier.uuidString,
        "reason": "disconnected",
      ])
    }

    func close(central: CBCentralManager) {
      guard !closed else { return }
      closed = true
      finish {
        $0(FlutterError(code: "disconnected", message: "closed", details: nil))
      }
      if peripheral.state == .connected || peripheral.state == .connecting {
        central.cancelPeripheralConnection(peripheral)
      }
    }

    func drop(code: String, central: CBCentralManager?) {
      guard !closed else { return }
      closed = true
      finish { $0(FlutterError(code: code, message: code, details: nil)) }
      if let central, peripheral.state == .connected || peripheral.state == .connecting {
        central.cancelPeripheralConnection(peripheral)
      }
      bridge?.emit([
        "event": "disconnected",
        "id": peripheral.identifier.uuidString,
        "reason": code,
      ])
    }

    private func characteristic(_ args: [String: Any]) -> CBCharacteristic? {
      guard let raw = args["characteristic"] as? String else { return nil }
      return characteristics[raw.lowercased()]
    }

    private func begin(
      _ result: @escaping FlutterResult,
      timeoutMs: Double,
      central: CBCentralManager?
    ) {
      pending = result
      let item = DispatchWorkItem { [weak self] in
        guard let self, !self.closed else { return }
        if self.ready {
          self.finish {
            $0(FlutterError(code: "timeout", message: "operation timed out", details: nil))
          }
        } else {
          self.drop(code: "timeout", central: central)
        }
      }
      timeoutItem = item
      DispatchQueue.main.asyncAfter(deadline: .now() + timeoutMs / 1000, execute: item)
    }

    private func finish(_ block: (FlutterResult) -> Void) {
      timeoutItem?.cancel()
      timeoutItem = nil
      guard let r = pending else { return }
      pending = nil
      block(r)
    }
  }
}

/// Lets BleBridge keep its event sink without conforming twice.
final class StreamHandlerBox: NSObject, FlutterStreamHandler {
  let onSink: (FlutterEventSink?) -> Void
  init(onSink: @escaping (FlutterEventSink?) -> Void) { self.onSink = onSink }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink)
    -> FlutterError?
  {
    onSink(events)
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    onSink(nil)
    return nil
  }
}

// MARK: - Vault bridge ("ourlock/vault")

/// Device-only Keychain storage: items never sync to iCloud and are
/// excluded from backups to other devices, so copied files are useless
/// without this phone — the iOS equivalent of Android Keystore sealing.
final class VaultBridge {
  private let service = "com.ourlock.app.vault"

  func register(messenger: FlutterBinaryMessenger) {
    FlutterMethodChannel(name: "ourlock/vault", binaryMessenger: messenger)
      .setMethodCallHandler { [self] call, result in
        let args = call.arguments as? [String: Any] ?? [:]
        switch call.method {
        case "read":
          result(read(key: args["key"] as? String ?? ""))
        case "write":
          if write(key: args["key"] as? String ?? "", value: args["value"] as? String ?? "") {
            result(nil)
          } else {
            result(FlutterError(code: "vault", message: "Keychain write failed", details: nil))
          }
        case "delete":
          delete(key: args["key"] as? String ?? "")
          result(nil)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
  }

  private func baseQuery(_ key: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: key,
      kSecAttrSynchronizable as String: false,
    ]
  }

  private func read(key: String) -> String? {
    var query = baseQuery(key)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
      let data = item as? Data
    else { return nil }
    return String(data: data, encoding: .utf8)
  }

  private func write(key: String, value: String) -> Bool {
    let data = Data(value.utf8)
    var query = baseQuery(key)
    let update: [String: Any] = [kSecValueData as String: data]
    if SecItemUpdate(query as CFDictionary, update as CFDictionary) == errSecSuccess {
      return true
    }
    query[kSecValueData as String] = data
    query[kSecAttrAccessible as String] =
      kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
  }

  private func delete(key: String) {
    SecItemDelete(baseQuery(key) as CFDictionary)
  }
}

// MARK: - System bridge ("ourlock/system")

final class SystemBridge: NSObject, NFCTagReaderSessionDelegate {
  private var nfcSession: NFCTagReaderSession?
  private var nfcResult: FlutterResult?

  func register(messenger: FlutterBinaryMessenger) {
    FlutterMethodChannel(name: "ourlock/system", binaryMessenger: messenger)
      .setMethodCallHandler { [self] call, result in
        let args = call.arguments as? [String: Any] ?? [:]
        switch call.method {
        case "share":
          share(text: args["text"] as? String ?? "", result: result)
        case "authenticate":
          authenticate(reason: args["reason"] as? String ?? "", result: result)
        case "openAppSettings", "openBluetoothSettings", "openLocationSettings":
          // iOS only allows deep-linking to this app's Settings page.
          if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
            result(true)
          } else {
            result(false)
          }
        case "nfcState":
          result(NFCTagReaderSession.readingAvailable ? "on" : "unsupported")
        case "nfcReadUid":
          nfcReadUid(result: result)
        case "nfcCancel":
          nfcSession?.invalidate()
          finishNfc(nil)
          result(nil)
        case "appInfo":
          let info = Bundle.main.infoDictionary ?? [:]
          result([
            "version": info["CFBundleShortVersionString"] as? String as Any?,
            "build": Int(info["CFBundleVersion"] as? String ?? "") as Any?,
            // iOS has no Internet permission; networking is always
            // available, unlike the permission-free Android build.
            "internet": true,
            "platform": "ios",
            "osVersion": UIDevice.current.systemVersion,
          ] as [String: Any?])
        default:
          result(FlutterMethodNotImplemented)
        }
      }
  }

  private func share(text: String, result: @escaping FlutterResult) {
    guard let root = UIApplication.shared.windows.first(where: { $0.isKeyWindow })?
      .rootViewController
    else {
      result(false)
      return
    }
    let sheet = UIActivityViewController(activityItems: [text], applicationActivities: nil)
    sheet.popoverPresentationController?.sourceView = root.view
    root.present(sheet, animated: true)
    result(true)
  }

  private func authenticate(reason: String, result: @escaping FlutterResult) {
    let context = LAContext()
    var error: NSError?
    guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
      result("unavailable")
      return
    }
    context.evaluatePolicy(
      .deviceOwnerAuthentication,
      localizedReason: reason.isEmpty ? "Confirm it's you" : reason
    ) { ok, evalError in
      DispatchQueue.main.async {
        if ok {
          result("success")
        } else if let e = evalError as? LAError,
          e.code == .userCancel || e.code == .appCancel || e.code == .systemCancel
        {
          result("cancelled")
        } else {
          result("failed")
        }
      }
    }
  }

  private func nfcReadUid(result: @escaping FlutterResult) {
    guard NFCTagReaderSession.readingAvailable else {
      result(nil)
      return
    }
    let previousSession = nfcSession
    finishNfc(nil)
    previousSession?.invalidate()
    nfcResult = result
    let session = NFCTagReaderSession(pollingOption: .iso14443, delegate: self, queue: .main)
    session?.alertMessage = "Hold the card near the top of your iPhone."
    nfcSession = session
    session?.begin()
  }

  private func finishNfc(_ uid: String?) {
    let r = nfcResult
    nfcResult = nil
    nfcSession = nil
    r?(uid)
  }

  func tagReaderSessionDidBecomeActive(_ session: NFCTagReaderSession) {}

  func tagReaderSession(_ session: NFCTagReaderSession, didInvalidateWithError error: Error) {
    // A replaced session can invalidate after its successor starts;
    // only the current session may complete the pending Flutter call.
    guard session === nfcSession else { return }
    finishNfc(nil)
  }

  func tagReaderSession(_ session: NFCTagReaderSession, didDetect tags: [NFCTag]) {
    guard session === nfcSession, let tag = tags.first else { return }
    let uid: Data?
    switch tag {
    case .miFare(let t): uid = t.identifier
    case .iso7816(let t): uid = t.identifier
    case .iso15693(let t): uid = t.identifier
    case .feliCa(let t): uid = t.currentIDm
    @unknown default: uid = nil
    }
    session.invalidate()
    finishNfc(uid?.map { String(format: "%02x", $0) }.joined())
  }
}

// MARK: - App delegate

@main
@objc class AppDelegate: FlutterAppDelegate {
  private let bleBridge = BleBridge()
  private let vaultBridge = VaultBridge()
  private let systemBridge = SystemBridge()

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)
    if let controller = window?.rootViewController as? FlutterViewController {
      let messenger = controller.binaryMessenger
      bleBridge.register(messenger: messenger)
      vaultBridge.register(messenger: messenger)
      systemBridge.register(messenger: messenger)
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
}
