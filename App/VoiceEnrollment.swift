import Foundation
import AVFoundation
import Security
import LocalAuthentication
import Observation

/// Only a user action in Settings can save or erase a reference. The
/// transient, automatically selected speaker never enters this store.
actor VoiceReferenceStore {
    static let shared=VoiceReferenceStore()
    enum Issue:Error {case inaccessible}
    private func item(_ profile:UUID)->[String:Any] {
        let context=LAContext()
        context.interactionNotAllowed=true
        return [kSecClass as String:kSecClassGenericPassword,
                kSecAttrService as String:"local.desktopassistant.app.voice-focus.v1",
                kSecAttrAccount as String:profile.uuidString,
                kSecAttrSynchronizable as String:false,
                kSecUseAuthenticationContext as String:context]
    }
    // One local Keychain item keeps the pair atomic. Existing single
    // references are never rewritten merely by opening the settings.
    private struct Pair:Codable {let voice:[Float];let whisper:[Float]}
    static func decode(_ bytes:Data)throws -> VoiceReference {
        guard bytes.count<=8192 else {throw Issue.inaccessible}
        let decoder=PropertyListDecoder()
        if let raw=try? decoder.decode([Float].self,from:bytes),let vector=VoiceVector(raw) {
            return VoiceReference(center:vector,enrolled:true)
        }
        guard let pair=try? decoder.decode(Pair.self,from:bytes),
              let normal=VoiceVector(pair.voice),let quiet=VoiceVector(pair.whisper) else {throw Issue.inaccessible}
        return VoiceReference(center:normal,enrolled:true,whisper:quiet)
    }
    static func encode(_ reference:VoiceReference)throws -> Data {
        guard reference.enrolled else {throw Issue.inaccessible}
        if let quiet=reference.whisper {
            return try PropertyListEncoder().encode(Pair(voice:reference.center.coordinates,whisper:quiet.coordinates))
        }
        return try PropertyListEncoder().encode(reference.center.coordinates)
    }
    func load(_ profile:UUID)throws -> VoiceReference? {
        var query=item(profile)
        query[kSecReturnData as String]=true
        query[kSecMatchLimit as String]=kSecMatchLimitOne
        var value:CFTypeRef?
        let status=SecItemCopyMatching(query as CFDictionary,&value)
        if status==errSecItemNotFound {return nil}
        guard status==errSecSuccess,let data=value as? Data else {throw Issue.inaccessible}
        return try Self.decode(data)
    }
    func save(_ reference:VoiceReference,profile:UUID)throws {
        let data=try Self.encode(reference)
        var query=item(profile)
        var status=SecItemUpdate(query as CFDictionary,[kSecValueData as String:data] as CFDictionary)
        if status==errSecItemNotFound {
            query[kSecValueData as String]=data
            query[kSecAttrAccessible as String]=kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            query[kSecAttrLabel as String]="Cloudy voice focus"
            status=SecItemAdd(query as CFDictionary,nil)
        }
        guard status==errSecSuccess else {throw Issue.inaccessible}
    }
    func setWhisper(_ quiet:VoiceVector?,profile:UUID)throws {
        guard let saved=try load(profile) else {throw Issue.inaccessible}
        try save(VoiceReference(center:saved.center,enrolled:true,whisper:quiet),profile:profile)
    }
    func forget(_ profile:UUID)throws {
        let status=SecItemDelete(item(profile) as CFDictionary)
        guard status==errSecSuccess || status==errSecItemNotFound else {throw Issue.inaccessible}
    }
}

@MainActor @Observable final class VoiceEnrollment {
    enum State:Equatable {case loading,automatic,saved,preparing,reading,review,saving,unavailable}
    private(set) var state:State = .loading
    private(set) var level=0.0
    private(set) var progress=0.0
    private(set) var error:String?
    private(set) var index=0
    private(set) var learningWhisper=false
    private(set) var whisperSaved=false
    private let prompts=[
        "Open a new tab and show me the weather for today.",
        "Please bring up my notes and start a shopping list.",
        "After this, go back to the previous window."
    ]
    var phrase:String {prompts.indices.contains(index) ? prompts[index] : ""}
    @ObservationIgnored private var saved=false
    @ObservationIgnored private var readings=[VoiceVector]()
    @ObservationIgnored private var profile:UUID?
    @ObservationIgnored private var current:Task<Void,Never>?
    @ObservationIgnored private var generation=UUID()
    @ObservationIgnored private var active:VoiceRecorder?

    func refresh(_ id:UUID) async {
        cancel()
        let token=generation
        profile=id
        saved=false
        whisperSaved=false
        state = .loading
        do {
            let value=try await VoiceReferenceStore.shared.load(id)
            guard token==generation,!Task.isCancelled else {return}
            saved=value != nil
            whisperSaved=value?.whisper != nil
            state=saved ? .saved : .automatic
        } catch {
            guard token==generation,!Task.isCancelled else {return}
            state = .unavailable
            self.error="Unlock the login Keychain to check your saved voice."
        }
    }
    func begin(_ id:UUID,whisper:Bool=false) {
        guard profile==id,state == (whisper ? .saved:.automatic) else {return}
        cancel()
        learningWhisper=whisper
        state = .review
    }
    func cancel() {
        generation=UUID()
        current?.cancel()
        current=nil
        if let active {_=active.finish(keep:false)}
        active=nil
        level=0;progress=0;index=0
        learningWhisper=false
        readings.removeAll()
        if state != .unavailable {
            error=nil
            state=saved ? .saved : .automatic
        }
    }
    func read() {
        guard state == .review,index<prompts.count,current==nil else {return}
        guard AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else {
            error="Choose Review access first and allow the microphone."
            return
        }
        state = .preparing
        error=nil
        level=0;progress=0
        let token=generation
        let uid=UserDefaults.standard.string(forKey:MicrophoneRoute.preference) ?? ""
        current=Task { [weak self] in
            guard let self else {return}
            defer {
                if generation==token {
                    current=nil
                    state = .review
                    level=0;progress=0
                }
            }
            do {
                let audio=try await capture(uid,token:token)
                try Task.checkCancellation()
                guard generation==token else {return}
                guard let audio,audio.voicedSeconds>=1.25 else {
                    error=learningWhisper ? "Move a little closer and whisper the full sentence." :
                        "That was too quiet or short. Read the full sentence at your usual volume."
                    return
                }
                let sample=try await VoiceEncoder.shared.extract(audio)
                guard generation==token,!Task.isCancelled else {return}
                guard VoiceReference.consistent(sample,with:readings) else {
                    error="I couldn’t get a consistent voice match. Try this line again in a quiet spot."
                    return
                }
                readings.append(sample.whole)
                index=readings.count
            } catch {
                guard token==generation,!Task.isCancelled else {return}
                self.error=error is VoiceModelIssue ? "The voice model couldn’t load. Reopen Cloudy." :
                    "Couldn’t read that microphone. Check the selected input and try again."
            }
        }
    }
    private func capture(_ uid:String,token:UUID) async throws -> VoiceExcerpt? {
        let recorder=try await VoiceRecorder.open(live:true,preferred:uid)
        defer {
            _=recorder.finish(keep:false,reuse:true)
            if active === recorder {active=nil}
        }
        try Task.checkCancellation()
        guard generation==token,let sample=recorder.liveSample else {throw CancellationError()}
        active=recorder
        sample.beginListening()
        var converter=VoiceResampler()
        var pcm=[Float]()
        let start=DispatchTime.now().uptimeNanoseconds
        state = .reading
        while progress<1 {
            try await Task.sleep(for:.milliseconds(35))
            try Task.checkCancellation()
            guard token==generation,!sample.lostAudio else {throw CancellationError()}
            while let block=sample.nextBlock() {
                pcm.append(contentsOf:converter.convert(block.0,rate:block.1).map{Float($0)/32768})
            }
            level=min(1,max(0,sample.level*(learningWhisper ? 22:7)))
            progress=min(1,Double(DispatchTime.now().uptimeNanoseconds-start)/5e9)
        }
        return learningWhisper ? VoiceExcerpt.committedSpeech(pcm) : VoiceExcerpt(pcm)
    }
    func save() {
        guard state == .review,index==3,let reference=VoiceReference.enrolled(readings) else {return}
        write(reference,whisperOnly:learningWhisper)
    }
    func forgetWhisper() {
        guard state == .saved,whisperSaved else {return}
        write(nil,whisperOnly:true)
    }
    func forget() {
        guard state == .saved else {return}
        write(nil)
    }
    private func write(_ reference:VoiceReference?,whisperOnly:Bool=false) {
        guard let profile,current==nil else {return}
        let token=generation
        let previous=state
        state = .saving
        error=nil
        current=Task { [weak self] in
            do {
                if whisperOnly {try await VoiceReferenceStore.shared.setWhisper(reference?.center,profile:profile)}
                else if let reference {try await VoiceReferenceStore.shared.save(reference,profile:profile)}
                else {try await VoiceReferenceStore.shared.forget(profile)}
                guard let self,generation==token else {return}
                saved=whisperOnly || reference != nil
                whisperSaved=whisperOnly && reference != nil
                cancel()
            } catch {
                guard let self,generation==token else {return}
                current=nil
                state=previous
                self.error="Couldn’t update the voice reference in Keychain. Try again."
            }
        }
    }
}
