import AppKit
import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import React

enum AudioControlHelper {
  static func defaultOutputDevice() -> AudioDeviceID {
    var deviceId = AudioDeviceID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultOutputDevice,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceId)
    return deviceId
  }

  static func getVolume() -> Int {
    let deviceId = defaultOutputDevice()
    guard deviceId != kAudioObjectUnknown else { return 100 }

    var volume: Float32 = 0
    var size = UInt32(MemoryLayout<Float32>.size)
    var virtualAddr = AudioObjectPropertyAddress(
      mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
      mScope: kAudioDevicePropertyScopeOutput,
      mElement: kAudioObjectPropertyElementMain
    )
    if AudioObjectHasProperty(deviceId, &virtualAddr) &&
        AudioObjectGetPropertyData(deviceId, &virtualAddr, 0, nil, &size, &volume) == noErr {
      return Int((min(max(volume, 0), 1) * 100).rounded())
    }

    var channelAddr = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyVolumeScalar,
      mScope: kAudioDevicePropertyScopeOutput,
      mElement: 1
    )
    if AudioObjectHasProperty(deviceId, &channelAddr) &&
        AudioObjectGetPropertyData(deviceId, &channelAddr, 0, nil, &size, &volume) == noErr {
      return Int((min(max(volume, 0), 1) * 100).rounded())
    }
    return 100
  }

  static func setVolume(_ level: Int) {
    let deviceId = defaultOutputDevice()
    guard deviceId != kAudioObjectUnknown else { return }

    let clamped = min(max(level, 0), 100)
    if clamped > 0 {
      setMute(false)
    }
    var scalar = Float32(clamped) / 100.0
    let size = UInt32(MemoryLayout<Float32>.size)
    var virtualAddr = AudioObjectPropertyAddress(
      mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
      mScope: kAudioDevicePropertyScopeOutput,
      mElement: kAudioObjectPropertyElementMain
    )
    if AudioObjectHasProperty(deviceId, &virtualAddr) {
      AudioObjectSetPropertyData(deviceId, &virtualAddr, 0, nil, size, &scalar)
      return
    }
    for ch in UInt32(1)...UInt32(2) {
      var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyVolumeScalar,
        mScope: kAudioDevicePropertyScopeOutput,
        mElement: ch
      )
      if AudioObjectHasProperty(deviceId, &addr) {
        AudioObjectSetPropertyData(deviceId, &addr, 0, nil, size, &scalar)
      }
    }
  }

  static func getMute() -> Bool {
    let deviceId = defaultOutputDevice()
    guard deviceId != kAudioObjectUnknown else { return false }

    var muted: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    var addr = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyMute,
      mScope: kAudioDevicePropertyScopeOutput,
      mElement: kAudioObjectPropertyElementMain
    )
    if AudioObjectHasProperty(deviceId, &addr) &&
        AudioObjectGetPropertyData(deviceId, &addr, 0, nil, &size, &muted) == noErr {
      return muted != 0
    }
    return false
  }

  static func setMute(_ muted: Bool) {
    let deviceId = defaultOutputDevice()
    guard deviceId != kAudioObjectUnknown else { return }

    var value: UInt32 = muted ? 1 : 0
    let size = UInt32(MemoryLayout<UInt32>.size)
    var addr = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyMute,
      mScope: kAudioDevicePropertyScopeOutput,
      mElement: kAudioObjectPropertyElementMain
    )
    if AudioObjectHasProperty(deviceId, &addr) {
      AudioObjectSetPropertyData(deviceId, &addr, 0, nil, size, &value)
    }
  }
}

@objc(AudioControlModule)
class AudioControlModule: NSObject {
  private let speechSynthesizer = AVSpeechSynthesizer()
  private var activeSound: NSSound?

  @objc static func requiresMainQueueSetup() -> Bool {
    return false
  }

  @objc func getVolume(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve(AudioControlHelper.getVolume())
  }

  @objc func setVolume(_ level: NSInteger, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    AudioControlHelper.setVolume(Int(level))
    resolve(nil)
  }

  @objc func getMute(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve(AudioControlHelper.getMute())
  }

  @objc func setMute(_ muted: Bool, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    AudioControlHelper.setMute(muted)
    resolve(nil)
  }

  @objc func getAudioDevices(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve("[]")
  }

  @objc func setAudioDevice(_ deviceId: NSString, resolver resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve(nil)
  }

  @objc func getAudioOutput(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    resolve("{}")
  }

  @objc func playBeep(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    DispatchQueue.main.async { [weak self] in
      self?.activeSound?.stop()
      if let sound = NSSound(named: NSSound.Name("Glass")) ?? NSSound(named: NSSound.Name("Ping")) {
        self?.activeSound = sound
        sound.play()
      } else {
        NSSound.beep()
      }
      resolve(true)
    }
  }

  @objc func speakText(
    _ text: NSString,
    language: NSString?,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    let trimmed = (text as String).trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      reject("TTS_EMPTY", "Text is required for speech synthesis", nil)
      return
    }
    let lang = (language as String?)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    DispatchQueue.main.async { [weak self] in
      guard let self = self else {
        resolve(false)
        return
      }
      if self.speechSynthesizer.isSpeaking {
        self.speechSynthesizer.stopSpeaking(at: .immediate)
      }
      let utterance = AVSpeechUtterance(string: trimmed)
      if !lang.isEmpty, let voice = AVSpeechSynthesisVoice(language: lang) {
        utterance.voice = voice
      }
      self.speechSynthesizer.speak(utterance)
      resolve(true)
    }
  }

  @objc func stopAudio(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
    DispatchQueue.main.async { [weak self] in
      self?.activeSound?.stop()
      self?.activeSound = nil
      self?.speechSynthesizer.stopSpeaking(at: .immediate)
      resolve(true)
    }
  }
}
