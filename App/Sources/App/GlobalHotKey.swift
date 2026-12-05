import Carbon.HIToolbox
import Foundation

/// One global keyboard shortcut via Carbon `RegisterEventHotKey` (no Input
/// Monitoring permission required). Each shortcut is its own instance, so a
/// conflict on one leaves the others working. Every instance's handler sees
/// every Copyloom hotkey and acts only on its own ID.
final class GlobalHotKey {
  enum RegistrationError: Error {
    case installHandler(OSStatus)
    case register(OSStatus)
  }

  static let quickPasteIdentifier: UInt32 = 1
  static let libraryIdentifier: UInt32 = 2
  static let pasteNextIdentifier: UInt32 = 3
  static let collectModeIdentifier: UInt32 = 4

  fileprivate static let signature: OSType = 0x4350_4C4D  // CPLM

  private let storage = HotKeyStorage()

  init(
    keyCode: Int, modifiers: Int, identifier: UInt32,
    action: @escaping @MainActor @Sendable () -> Void
  ) throws {
    let box = HotKeyCallbackBox(identifier: identifier, action: action)
    storage.box = box

    var eventType = EventTypeSpec(
      eventClass: OSType(kEventClassKeyboard),
      eventKind: UInt32(kEventHotKeyPressed)
    )
    let installStatus = InstallEventHandler(
      GetApplicationEventTarget(),
      copyloomHotKeyHandler,
      1,
      &eventType,
      Unmanaged.passUnretained(box).toOpaque(),
      &storage.eventHandlerReference
    )
    guard installStatus == noErr else {
      throw RegistrationError.installHandler(installStatus)
    }
    let registerStatus = RegisterEventHotKey(
      UInt32(keyCode),
      UInt32(modifiers),
      EventHotKeyID(signature: Self.signature, id: identifier),
      GetApplicationEventTarget(),
      0,
      &storage.hotKeyReference
    )
    guard registerStatus == noErr else {
      storage.unregister()
      throw RegistrationError.register(registerStatus)
    }
  }
}

private nonisolated final class HotKeyStorage: @unchecked Sendable {
  var hotKeyReference: EventHotKeyRef?
  var eventHandlerReference: EventHandlerRef?
  /// Kept alive until the handler that points at it is removed.
  var box: HotKeyCallbackBox?

  func unregister() {
    if let hotKeyReference {
      UnregisterEventHotKey(hotKeyReference)
      self.hotKeyReference = nil
    }
    if let eventHandlerReference {
      RemoveEventHandler(eventHandlerReference)
      self.eventHandlerReference = nil
    }
    box = nil
  }

  deinit {
    unregister()
  }
}

private final class HotKeyCallbackBox: NSObject, @unchecked Sendable {
  let identifier: UInt32
  let action: @MainActor @Sendable () -> Void

  init(identifier: UInt32, action: @escaping @MainActor @Sendable () -> Void) {
    self.identifier = identifier
    self.action = action
  }

  @objc func invoke() {
    Task { @MainActor in action() }
  }
}

private let copyloomHotKeyHandler: EventHandlerUPP = { _, event, userData in
  guard let event, let userData else { return OSStatus(eventNotHandledErr) }
  let box = Unmanaged<HotKeyCallbackBox>.fromOpaque(userData).takeUnretainedValue()
  var pressed = EventHotKeyID(signature: 0, id: 0)
  let status: OSStatus = withUnsafeMutablePointer(to: &pressed) { pointer in
    pointer.withMemoryRebound(
      to: UInt8.self, capacity: MemoryLayout<EventHotKeyID>.size
    ) { bytes in
      GetEventParameter(
        event,
        UInt32(kEventParamDirectObject),
        UInt32(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        bytes
      )
    }
  }
  guard status == noErr else { return OSStatus(eventNotHandledErr) }
  guard pressed.signature == GlobalHotKey.signature, pressed.id == box.identifier else {
    return OSStatus(eventNotHandledErr)
  }
  box.performSelector(
    onMainThread: #selector(HotKeyCallbackBox.invoke), with: nil, waitUntilDone: false)
  return noErr
}
