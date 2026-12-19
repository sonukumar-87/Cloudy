import SwiftUI
import AVFoundation
import CoreAudio
import AssistantCore
import AssistantControl
import AssistantPermissions

/// Only closed event names and numeric values cross this boundary. The
/// writer has no API for passing a transcript, audio, device name or URL.
final class MicTrace: @unchecked Sendable {
    static let shared = MicTrace()
    static let file:URL = {
        let build = Bundle.main.bundleURL.deletingLastPathComponent()
        let folder = build.lastPathComponent == "Build" && !InstallLocations.packaged ? build.appendingPathComponent("Diagnostics") :
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Cloudy")
        return folder.appendingPathComponent("Cloudy-mic.log")
    }()
    private let queue = DispatchQueue(label:"Cloudy.voice.events",qos:.utility)
    private var stream:FileHandle?
    private var total = 0
    private func open() throws {
        let url = Self.file
        try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
        if !FileManager.default.fileExists(atPath:url.path) {
            try Data().write(to:url,options:.atomic)
        }
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
        let output = try FileHandle(forWritingTo:url)
        total = Int(try output.seekToEnd())
        stream = output
    }
    func begin(_ permissions:[(Capability,AccessState)],requireName:Bool,liveAPI:Bool=false) {
        let states = permissions.map{"\($0.0.rawValue)=\($0.1.rawValue)"}.joined(separator:" ")
        let engine=LocalSpeechEngine.current(LiveSpeechLocale.preferred())
        let source=liveAPI ? "gpt_live" : (engine == .apple ? "mac_dictation":engine.rawValue)
        let line = "session \(states) requireName=\(requireName) source=\(source) vad=adaptive silence_ms=295"
        queue.async {
            do {try self.open(); self.append(line)} catch {self.stream = nil}
        }
    }
    func beginLocalCheck(requireName:Bool) {
        queue.async {
            do {
                try self.open()
                self.append("check_start requireName=\(requireName) source=parakeet")
            } catch {self.stream=nil}
        }
    }
    func end(check:Bool=false) {
        queue.async {
            self.append(check ? "check_end" : "session_end")
            try? self.stream?.close()
            self.stream = nil
        }
    }
    func event(_ name:StaticString,_ value:Int = 0) {
        queue.async {self.append("\(name) value=\(value)")}
    }
    func paused(_ source:ComposerSession.PauseSource,completed:Int) {
        queue.async {self.append("task_paused value=\(completed) source=\(source.rawValue)")}
    }
    // Only command kinds and fixed failure codes. Never include literal
    // keys, coordinates, selected controls, user words or arguments.
    func operation(_ kind:DesktopCommand.Kind,elapsed:Int) {
        queue.async {self.append("executed kind=\(kind.rawValue) elapsed_ms=\(elapsed)")}
    }
    func inputFailure(_ reason:DesktopInputFailure,kind:DesktopCommand.Kind?) {
        queue.async {self.append("input_failure kind=\(kind?.rawValue ?? "unknown") reason=\(String(describing:reason))")}
    }
    func incompleteAction(_ kind:DesktopCommand.Kind) {
        queue.async {self.append("action_incomplete kind=\(kind.rawValue)")}
    }
    func timeline(_ name:VoiceTimeline.Event,turn:Int) {
        queue.async {self.append("\(name.rawValue) turn=\(turn)")}
    }
    func route(_ device:UInt32,category:StaticString,hz:Int,channels:Int,echo:Bool,muted:Bool) {
        queue.async {self.append("input id=\(device) type=\(category) hz=\(hz) channels=\(channels) echo=\(echo) muted=\(muted)")}
    }
    private func append(_ line:String) {
        guard let stream else {return}
        let data = Data("\(Int64(Date().timeIntervalSince1970*1000)) \(line)\n".utf8)
        do {
            if total + data.count > 1_048_576 {
                try stream.truncate(atOffset:0)
                try stream.seek(toOffset:0)
                total = 0
            }
            try stream.write(contentsOf:data)
            total += data.count
        } catch {self.stream = nil}
    }
}

struct MicrophoneRoute:Identifiable,Sendable {
    let title:String
    let type:StaticString
    let id:AudioDeviceID
    let uid:String
    let builtIn:Bool
    static let preference = "cloudy.inputDeviceUID"
    private static let system = AudioObjectID(kAudioObjectSystemObject)
    private static func ids(_ device:AudioObjectID,_ key:AudioObjectPropertySelector,
                            scope:AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)->[UInt32] {
        var address = AudioObjectPropertyAddress(mSelector:key,mScope:scope,mElement:kAudioObjectPropertyElementMain)
        var bytes:UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device,&address,0,nil,&bytes) == noErr,bytes > 0 else {return []}
        var values = Array(repeating:UInt32(0),count:Int(bytes)/MemoryLayout<UInt32>.size)
        let status = values.withUnsafeMutableBytes { raw in
            AudioObjectGetPropertyData(device,&address,0,nil,&bytes,raw.baseAddress!)
        }
        return status == noErr ? values : []
    }
    private static func string(_ device:AudioObjectID,_ key:AudioObjectPropertySelector)->String? {
        var address = AudioObjectPropertyAddress(mSelector:key,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
        var label:Unmanaged<CFString>?
        var bytes = UInt32(MemoryLayout.size(ofValue:label))
        guard AudioObjectGetPropertyData(device,&address,0,nil,&bytes,&label) == noErr,let label else {return nil}
        return label.takeRetainedValue() as String
    }
    init(_ device:AudioDeviceID) {
        id = device
        let kind = Self.ids(device,kAudioDevicePropertyTransportType).first ?? 0
        builtIn = kind == kAudioDeviceTransportTypeBuiltIn
        switch kind {
        case kAudioDeviceTransportTypeBuiltIn:type = "built-in"
        case kAudioDeviceTransportTypeBluetooth,kAudioDeviceTransportTypeBluetoothLE:type = "bluetooth"
        case kAudioDeviceTransportTypeUSB:type = "usb"
        case kAudioDeviceTransportTypeVirtual:type = "virtual"
        case kAudioDeviceTransportTypeAggregate:type = "aggregate"
        default:type = "other"
        }
        title = Self.string(device,kAudioObjectPropertyName) ?? "Default microphone"
        uid = Self.string(device,kAudioDevicePropertyDeviceUID) ?? String(device)
    }
    static var defaultID:AudioDeviceID {ids(system,kAudioHardwarePropertyDefaultInputDevice).first ?? 0}
    static var outputID:AudioDeviceID {ids(system,kAudioHardwarePropertyDefaultOutputDevice).first ?? 0}
    static var inputs:[Self] {
        ids(system,kAudioHardwarePropertyDevices).filter {
            !ids($0,kAudioDevicePropertyStreams,scope:kAudioDevicePropertyScopeInput).isEmpty &&
            ids($0,kAudioDevicePropertyDeviceIsAlive).first != 0
        }.map(Self.init).sorted { a,b in
            a.builtIn != b.builtIn ? a.builtIn : a.title.localizedStandardCompare(b.title) == .orderedAscending
        }
    }
    static func preferred(_ uid:String)->Self {
        // In automatic mode avoid querying the name, UID and channel list
        // of every connected peripheral before the first microphone tap.
        if uid.isEmpty {
            let current=defaultID
            if current != 0,
               ids(current,kAudioDevicePropertyTransportType).first == kAudioDeviceTransportTypeBuiltIn,
               ids(current,kAudioDevicePropertyDeviceIsAlive).first != 0 {
                return Self(current)
            }
            let devices = ids(system,kAudioHardwarePropertyDevices)
            if let builtIn = devices.first(where:{ device in
                ids(device,kAudioDevicePropertyTransportType).first == kAudioDeviceTransportTypeBuiltIn &&
                ids(device,kAudioDevicePropertyDeviceIsAlive).first != 0 &&
                !ids(device,kAudioDevicePropertyStreams,scope:kAudioDevicePropertyScopeInput).isEmpty
            }) {return Self(builtIn)}
            return Self(defaultID)
        }
        let list = inputs
        return list.first{$0.uid == uid} ?? list.first(where:{ $0.builtIn }) ?? Self(defaultID)
    }
    static func active(_ node:AVAudioInputNode,requested:Self)->Self {
        let id = node.auAudioUnit.deviceID
        if id == requested.id {return requested}
        if node.isVoiceProcessingEnabled {
            let members = ids(id,kAudioAggregateDevicePropertyActiveSubDeviceList)
            if members.contains(requested.id) {return requested}
            if let other = inputs.first(where:{members.contains($0.id)}) {return other}
            if id == 0 || requested.id == defaultID {return Self(defaultID)}
        }
        return Self(id == 0 ? defaultID : id)
    }
}

/// The system input stays unchanged. The engine binds only Cloudy's input.
struct MicChooser:View {
    @AppStorage(MicrophoneRoute.preference) private var choice = ""
    @State private var routes:[MicrophoneRoute] = []
    var compactTitle:String?
    private var title: String {
        if !choice.isEmpty {
            return routes.first(where: { $0.uid == choice })?.title ?? "Microphone unavailable"
        }
        return compactTitle ?? routes.first(where: { $0.builtIn })?.title ?? "Automatic"
    }
    var body:some View {
        Menu {
            Button {choice = ""} label: {
                Label("Automatic · Built-in preferred",systemImage:choice.isEmpty ? "checkmark" : "mic")
            }
            Divider()
            ForEach(routes) { route in
                Button {choice = route.uid} label: {
                    Label(route.title,systemImage:choice == route.uid ? "checkmark" : "mic")
                }
            }
        } label: {
            HStack(spacing:4) {
                Text(verbatim: title).lineLimit(1).truncationMode(.middle).privacySensitive()
                Image(systemName:"chevron.down").font(.caption2)
            }
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .fixedSize(horizontal:false,vertical:true)
        .accessibilityLabel("Choose microphone")
        .accessibilityValue(title)
        .accessibilityIdentifier("cloudy.microphonePicker")
        .onAppear {routes = MicrophoneRoute.inputs}
        .onReceive(NotificationCenter.default.publisher(for:AVCaptureDevice.wasConnectedNotification)) {_ in routes = MicrophoneRoute.inputs}
        .onReceive(NotificationCenter.default.publisher(for:AVCaptureDevice.wasDisconnectedNotification)) {_ in routes = MicrophoneRoute.inputs}
    }
}

enum MicrophoneLevel {
    /// The recorder publishes 12 × RMS. Use the same dB scale in both meters.
    static func strength(_ level: Double) -> Double {
        guard level.isFinite, level > 0 else { return 0 }
        let decibels = 20 * log10(max(0.0001, min(1, level) / 12))
        return min(1, max(0, (decibels + 70) / 48))
    }
}

struct InlineMicMeter: View {
    let level: Double
    let motion: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        let strength = MicrophoneLevel.strength(level)
        let animate = motion && !reduced
        HStack(spacing: 1.5) {
            ForEach([4, 8, 10, 6, 3], id: \.self) { amplitude in
                Capsule()
                    .frame(width: 2, height: 2 + Double(amplitude) * (animate ? strength : 0.65))
            }
        }
        .foregroundStyle(Color(rgb: 0xb8efe8).opacity(0.57 + 0.43 * strength))
        .frame(width: 16, height: 12)
        .animation(animate ? .linear(duration: 0.075) : nil, value: strength)
        .accessibilityHidden(true)
    }
}

/// Only mounted inside the deliberately opened activity popover.
struct MicrophoneStatus: View {
    let session: ComposerSession
    let motion: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced

    private var signal: String {
        if session.switchingInput { return "Switching input" }
        if !session.autoAsk { return "Recording" }
        if session.listeningStatus == "Starting mic" { return "Starting mic" }
        if session.listeningStatus.hasPrefix("No mic signal") { return "No mic signal" }
        return session.speaking ? "Hearing you" : "Listening"
    }

    var body: some View {
        let strength = MicrophoneLevel.strength(session.meter)
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Image(systemName: "mic.fill").foregroundStyle(.mint).accessibilityHidden(true)
                if session.autoAsk {
                    MicChooser(compactTitle: session.inputTitle)
                        .disabled(session.switchingInput)
                } else {
                    Text(verbatim: session.inputTitle)
                        .lineLimit(1).truncationMode(.middle).privacySensitive()
                }
            }
            GeometryReader { rect in
                Capsule().fill(.white.opacity(0.15)).overlay(alignment: .leading) {
                    Capsule().fill(LinearGradient(colors: [.mint, .cyan], startPoint: .leading, endPoint: .trailing))
                        .frame(width: rect.size.width * strength)
                        .animation(reduced || !motion ? nil : .linear(duration: 0.075), value: strength)
                }
            }
            .frame(height: 6)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Microphone level")
            .accessibilityValue("\(Int(strength * 100)) percent")
            .accessibilityIdentifier("composer.micLevel")
            HStack {
                Text(signal)
                Spacer()
                Text(session.echoEnabled ? "Echo cancellation on" : "Direct input")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if session.autoAsk && session.listeningStatus == "No mic signal" && !session.switchingInput {
                HStack(spacing:8) {
                    Text("Check mute or reconnect this input.").font(.caption).fixedSize(horizontal:false,vertical:true)
                    Spacer(minLength:2)
                    Button("Retry mic") {session.retryInput()}
                        .buttonStyle(.bordered).controlSize(.small)
                        .accessibilityIdentifier("composer.retryMic")
                }
            }
        }
    }
}
