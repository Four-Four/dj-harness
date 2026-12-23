// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import AVFoundation
import Accelerate
import AudioToolbox
import CoreAudio
import Darwin
import Foundation

/// A stable, user-facing description of a Core Audio output device. Device
/// UIDs, rather than transient AudioObjectIDs, are persisted across launches.
struct AudioOutputDevice: Identifiable, Hashable, Sendable {
  let id: String
  let audioObjectID: AudioObjectID
  let name: String
  let outputChannelCount: Int
  let nominalSampleRate: Double
  let isSystemDefault: Bool
  var transport: UInt32 = kAudioDeviceTransportTypeUnknown
  var isBuiltIn: Bool { transport == kAudioDeviceTransportTypeBuiltIn }
  var isAirPlay: Bool { transport == kAudioDeviceTransportTypeAirPlay }
  var isBluetooth: Bool {
    transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
  }
  var isWireless: Bool { isAirPlay || isBluetooth }
  var transportName: String {
    switch transport {
    case kAudioDeviceTransportTypeAirPlay: return "AirPlay"
    case kAudioDeviceTransportTypeBluetooth: return "Bluetooth"
    case kAudioDeviceTransportTypeBluetoothLE: return "Bluetooth LE"
    case kAudioDeviceTransportTypeBuiltIn: return "Built-in"
    case kAudioDeviceTransportTypeUSB: return "USB"
    default: return String(format: "Core Audio 0x%08X", transport)
    }
  }

  var detail: String {
    let rate = nominalSampleRate > 0 ? " · \(Int(nominalSampleRate / 1_000)) kHz" : ""
    return "\(outputChannelCount) out\(rate)"
  }
}

struct RadioOutputRoute: Equatable {
  let device: AudioOutputDevice
  // An empty UID lets the native renderer follow the Mac default.
  let pinnedUID: String

  static func resolve(_ preference: String, in devices: [AudioOutputDevice],
                      avoiding failed: Self? = nil) -> Self? {
    let system = devices.first(where: \.isSystemDefault).map { Self(device: $0, pinnedUID: "") }
    let preferred = preference.isEmpty ? system : devices.first { $0.id == preference }
      .map { Self(device: $0, pinnedUID: $0.isAirPlay && $0.isSystemDefault ? "" : preference) } ?? system
    if let preferred, preferred != failed { return preferred }
    if let system, system.device.id != failed?.device.id { return system }
    // Mac Sound can still point at a disconnected wireless receiver after wake.
    // Bind the fallback to the built-in output so it cannot follow that receiver.
    if (system == nil || failed?.device.isWireless == true),
       let local = devices.first(where: { $0.isBuiltIn && $0.id != failed?.device.id }) {
      return Self(device: local, pinnedUID: local.id)
    }
    return preferred
  }

  static func == (lhs: Self, rhs: Self) -> Bool {
    let a = lhs.device, b = rhs.device
    return lhs.pinnedUID == rhs.pinnedUID && a.id == b.id && a.audioObjectID == b.audioObjectID
      && a.transport == b.transport && a.outputChannelCount == b.outputChannelCount
      && a.nominalSampleRate == b.nominalSampleRate && (!a.isAirPlay || a.name == b.name)
  }
}

enum AudioDeviceCatalog {
  // macOS can report an alive, two-channel AirPlay device even when no
  // receiver has been chosen. Wait for Sound to select its destination.
  static func playbackDevices(in inventory: [AudioOutputDevice]) -> [AudioOutputDevice] {
    inventory.filter { !$0.isAirPlay || $0.isSystemDefault }
  }

  static func playbackDevices() -> [AudioOutputDevice] {
    playbackDevices(in: outputDevices())
  }

  static func output(for uid: String, in devices: [AudioOutputDevice]) -> AudioOutputDevice? {
    uid.isEmpty ? devices.first(where: \.isSystemDefault) : devices.first { $0.id == uid }
  }

  static func outputDevices() -> [AudioOutputDevice] {
    let defaultID = defaultOutputDeviceID()
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDevices,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var byteCount: UInt32 = 0
    guard
      AudioObjectGetPropertyDataSize(
        AudioObjectID(kAudioObjectSystemObject),
        &address,
        0,
        nil,
        &byteCount
      ) == noErr,
      byteCount >= UInt32(MemoryLayout<AudioObjectID>.size)
    else { return [] }

    let count = Int(byteCount) / MemoryLayout<AudioObjectID>.size
    var ids = Array(repeating: AudioObjectID(0), count: count)
    let status = ids.withUnsafeMutableBytes { bytes in
      AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject),
        &address,
        0,
        nil,
        &byteCount,
        bytes.baseAddress!
      )
    }
    guard status == noErr else { return [] }

    if let defaultID, !ids.contains(defaultID) { ids.append(defaultID) }
    return ids.compactMap { id in
      let channels = outputChannelCount(id)
      guard channels > 0, isAlive(id),
        let uid = stringProperty(id, selector: kAudioDevicePropertyDeviceUID),
        let name = stringProperty(id, selector: kAudioObjectPropertyName),
        name != "four-four Private Routing"
      else { return nil }
      return AudioOutputDevice(
        id: uid,
        audioObjectID: id,
        name: name,
        outputChannelCount: channels,
        nominalSampleRate: doubleProperty(id, selector: kAudioDevicePropertyNominalSampleRate) ?? 0,
        isSystemDefault: id == defaultID,
        transport: transportType(id) ?? kAudioDeviceTransportTypeUnknown
      )
    }
    .sorted {
      if $0.isSystemDefault != $1.isSystemDefault { return $0.isSystemDefault }
      return $0.name.localizedStandardCompare($1.name) == .orderedAscending
    }
  }

  static func defaultOutputDeviceID() -> AudioObjectID? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultOutputDevice,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var deviceID = AudioObjectID(0)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    guard
      AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject),
        &address,
        0,
        nil,
        &size,
        &deviceID
      ) == noErr,
      deviceID != AudioObjectID(kAudioObjectUnknown)
    else { return nil }
    return deviceID
  }

  private static func stringProperty(
    _ id: AudioObjectID,
    selector: AudioObjectPropertySelector
  ) -> String? {
    var address = AudioObjectPropertyAddress(
      mSelector: selector,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr,
      let value
    else { return nil }
    return value.takeRetainedValue() as String
  }

  private static func transportType(_ id: AudioObjectID) -> UInt32? {
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var value: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : nil
  }

  private static func isAlive(_ id: AudioObjectID) -> Bool {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyDeviceIsAlive,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectHasProperty(id, &address) else { return true }
    var value: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr && value != 0
  }

  private static func doubleProperty(
    _ id: AudioObjectID,
    selector: AudioObjectPropertySelector
  ) -> Double? {
    var address = AudioObjectPropertyAddress(
      mSelector: selector,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var value = 0.0
    var size = UInt32(MemoryLayout<Double>.size)
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else {
      return nil
    }
    return value
  }

  private static func outputChannelCount(_ id: AudioObjectID) -> Int {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyStreamConfiguration,
      mScope: kAudioDevicePropertyScopeOutput,
      mElement: kAudioObjectPropertyElementMain
    )
    var byteCount: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &byteCount) == noErr,
      byteCount >= UInt32(MemoryLayout<AudioBufferList>.size)
    else { return 0 }

    let raw = UnsafeMutableRawPointer.allocate(
      byteCount: Int(byteCount),
      alignment: MemoryLayout<AudioBufferList>.alignment
    )
    defer { raw.deallocate() }
    let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &byteCount, list) == noErr else {
      return 0
    }
    return UnsafeMutableAudioBufferListPointer(list).reduce(0) {
      $0 + Int($1.mNumberChannels)
    }
  }
}

/// HAL changes can precede an engine notification, including while the engine is stopped.
final class RadioDeviceObservation {
  private let queue: DispatchQueue
  private let change: (Bool) -> Void
  private var addresses: [AudioObjectPropertyAddress] = []
  private lazy var handler: AudioObjectPropertyListenerBlock = { [weak self] count, values in
    guard let self else { return }
    let restarted = UnsafeBufferPointer(start: values, count: Int(count)).contains {
      $0.mSelector == kAudioHardwarePropertyServiceRestarted
    }
    if restarted {
      removeListeners()
      addListeners()
    }
    change(restarted)
  }

  init(queue: DispatchQueue, change: @escaping (Bool) -> Void) {
    self.queue = queue
    self.change = change
    addListeners()
  }

  private func addListeners() {
    for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice,
                     kAudioHardwarePropertyServiceRestarted] {
      var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
      if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, handler) == noErr {
        addresses.append(address)
      }
    }
  }

  private func removeListeners() {
    for var address in addresses {
      AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, handler)
    }
    addresses.removeAll()
  }
  deinit { removeListeners() }
}
