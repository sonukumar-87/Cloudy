import Foundation
import AssistantCore

/// The background driver has no access to DesktopInput, the clipboard or the
/// foreground planner. Every command names a control observed in this window.
@MainActor protocol WindowSurface: AnyObject {
    func readWindow() async throws -> WindowSample
    func press(_ index:Int) async throws
    func set(_ index:Int,value:String) async throws
    func scroll(_ index:Int,down:Bool) async throws
    func close()
}

struct WindowSample: Sendable {
    let image:Data
    let text:String
    let size:CGSize
    func matches(_ phrase:String) -> Bool {
        // The AX row metadata itself (a role, command or index) isn't a value.
        let value = phrase.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !value.isEmpty else {return false}
        return text.split(separator:"\n").contains { row in
            guard !row.contains("] Menu ") else {return false}
            var inside=false, escape=false, shown=""
            for ch in row {
                if escape {shown.append(ch);escape=false;continue}
                if ch=="\"" {
                    if inside && shown.localizedCaseInsensitiveContains(value) {return true}
                    inside.toggle()
                    shown=""
                } else if inside {
                    if ch=="\\" {escape=true} else {shown.append(ch)}
                }
            }
            return false
        }
    }
}

enum WindowPlanError: LocalizedError, Equatable {
    case timeout, capacity
    case invalid, expired, inUse, limit, noChange, unknown, missing, localOnly, foregroundVision, unsupported, revised
    var errorDescription:String? {
        switch self {
        case .revised: "Task updated. Checking the window again."
        case .invalid: "I couldn’t read a window action. Check the model or adjust the task."
        case .expired: "This view changed. Observe the window again before acting."
        case .inUse: "An agent is already using this app. Choose another app or stop its task."
        case .limit: "This task reached its step limit."
        case .timeout: "Session ended at the time limit."
        case .capacity: "Four window agents are already working. Stop one to start another."
        case .noChange: "The window hasn’t changed. I stopped before repeating the action."
        case .unknown: "That window session has ended. Start a new one in Cloudy."
        case .missing: "Choose a saved model for this agent."
        case .localOnly: "Connect a local model server on this Mac and try again."
        case .foregroundVision: "Choose a vision model for desktop control. Text models can use window controls in Agents."
        case .unsupported: "This control needs foreground input. Open the app to continue."
        }
    }
}

enum WindowOperation: Equatable, Sendable, Decodable {
    case press(Int), set(Int,String), scroll(Int,Bool), wait(String)
    private enum CodingKeys:String,CodingKey {case type,index,value,down,text}
    private struct Field:CodingKey {
        let stringValue:String
        let intValue:Int? = nil
        init?(intValue:Int) {return nil}
        init?(stringValue:String) {self.stringValue=stringValue}
    }
    init(from decoder:Decoder) throws {
        let fields=Set(try decoder.container(keyedBy:Field.self).allKeys.map(\.stringValue))
        let c=try decoder.container(keyedBy:CodingKeys.self)
        func index()throws->Int {
            let n=try c.decode(Int.self,forKey:.index)
            guard (1...4096).contains(n) else {throw WindowPlanError.invalid}
            return n
        }
        func shortText(_ key:CodingKeys,limit:Int)throws->String {
            let value=try c.decode(String.self,forKey:key)
            guard !value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                  value.utf8.count<=limit,!value.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains),
                  LogRedactor.clean(value) == value else {throw WindowPlanError.invalid}
            return value
        }
        switch try c.decode(String.self,forKey:.type) {
        case "press" where fields == ["type","index"]: self = .press(try index())
        case "set" where fields == ["type","index","value"]: self = .set(try index(),try shortText(.value,limit:4096))
        case "scroll" where fields == ["type","index","down"]: self = .scroll(try index(),try c.decode(Bool.self,forKey:.down))
        case "wait" where fields == ["type","text"]: self = .wait(try shortText(.text,limit:240))
        default:throw WindowPlanError.invalid
        }
    }
    var label:String {
        switch self {
        case .press: "press"
        case .set: "set"
        case .scroll: "scroll"
        case .wait: "wait"
        }
    }
}

struct WindowPlan: Sendable, Equatable {
    enum Conclusion:String,Sendable {case done,blocked,ask,answer}
    let actions:[WindowOperation]
    let finish:Conclusion?
    let message:String

    static func check(_ actions:[WindowOperation]) throws {
        guard (1...8).contains(actions.count) else {throw WindowPlanError.invalid}
        // A fresh observation is required once a wait has returned. No
        // indices from the earlier view can name controls in the new one.
        for operation in actions.dropLast() {
            if case .wait=operation {throw WindowPlanError.invalid}
        }
    }
    static func parse(_ raw:String) throws -> Self {
        guard raw.utf8.count<=16_384 else {throw WindowPlanError.invalid}
        var value=raw.trimmingCharacters(in:.whitespacesAndNewlines)
        let fence=String(repeating:"\u{60}",count:3)
        if value.hasPrefix(fence) && value.hasSuffix(fence),
           let first=value.firstIndex(of:"\n"),[fence+"json",fence].contains(value[..<first].lowercased()) {
            value=String(value[first...].dropLast(3)).trimmingCharacters(in:.whitespacesAndNewlines)
        }
        guard let data=value.data(using:.utf8),let object=try? JSONSerialization.jsonObject(with:data) as? [String:Any] else {
            throw WindowPlanError.invalid
        }
        if Set(object.keys)==["actions"],let payload=object["actions"],
           let a=try? JSONDecoder().decode([WindowOperation].self,from:JSONSerialization.data(withJSONObject:payload,options:.fragmentsAllowed)) {
            try check(a)
            return .init(actions:a,finish:nil,message:"")
        }
        guard Set(object.keys)==["finish","message"],let result=object["finish"] as? String,let kind=Conclusion(rawValue:result),
              let message=object["message"] as? String,!message.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              message.utf8.count<=4096,LogRedactor.clean(message)==message else {throw WindowPlanError.invalid}
        return .init(actions:[],finish:kind,message:message)
    }
}

@MainActor final class WindowBatch {
    struct View {
        let id=UUID()
        let sample:WindowSample
        let date=ContinuousClock.now
    }
    private let surface:any WindowSurface
    private let lifetime:ContinuousClock.Instant
    private let waitBudget:Duration
    private(set) var current:View?
    private(set) var completed=0
    private(set) var closed=false
    private(set) var busy=false
    private(set) var receipt=""
    private let allowance:Int
    private var unchanged:[WindowOperation]?
    private var awaitingChange:WindowSample?

    init(surface:any WindowSurface,limit:Int=100,duration:Duration = .seconds(600),wait:Duration = .seconds(3)) {
        self.surface=surface
        lifetime=ContinuousClock.now.advanced(by:duration)
        allowance=min(100,max(1,limit))
        waitBudget=wait
    }
    func close() {
        guard !closed else {return}
        closed=true
        current=nil
        unchanged=nil
        awaitingChange=nil
        surface.close()
    }
    func rankMenus(for request:String) {(surface as? WindowMenuSurface)?.focusSearch(request)}
    func check() throws {
        try Task.checkCancellation()
        guard !closed else {throw WindowPlanError.unknown}
        guard .now < lifetime else {throw WindowPlanError.timeout}
    }
    private func sample() async throws -> View {
        try check()
        let value=try await surface.readWindow()
        try check()
        if let earlier=awaitingChange, Self.changed(from:earlier,to:value) {
            awaitingChange=nil
            unchanged=nil
        }
        return View(sample:value)
    }
    private static func changed(from prior:WindowSample,to current:WindowSample)->Bool {
        // A different search term can change the list of suggested commands
        // without changing the window. Never count that as action evidence.
        func contents(_ text:String)->[Substring] {
            text.split(separator:"\n").filter{!$0.contains("] Menu ")}
        }
        return prior.image != current.image || contents(prior.text) != contents(current.text)
    }
    func observe() async throws -> View {
        try check()
        guard !busy else {throw WindowPlanError.inUse}
        busy=true
        current=nil
        defer {busy=false}
        let now=try await sample()
        current=now
        return now
    }
    func apply(_ actions:[WindowOperation],snapshot:UUID,beforeAction:() async throws -> Void = {},
               valid:()->Bool = {true}) async throws -> View {
        func currentRevision() throws {
            try check()
            guard valid() else {throw WindowPlanError.revised}
        }
        try currentRevision()
        guard !busy else {throw WindowPlanError.inUse}
        guard let prior=current,prior.id==snapshot,prior.date.duration(to:.now) < .seconds(45) else {throw WindowPlanError.expired}
        try WindowPlan.check(actions)
        guard completed+actions.count<=allowance else {throw WindowPlanError.limit}
        guard unchanged != actions else {throw WindowPlanError.noChange}
        // Spend the snapshot before awaiting AX work. Concurrent clients
        // cannot replay a batch, including when the connection disappears.
        busy=true
        current=nil
        defer {busy=false}
        var result:View?
        var receipts=[String]()
        receipt=""
        for action in actions {
            try await beforeAction()
            try currentRevision()
            guard prior.date.duration(to:.now) < .seconds(45) else {throw WindowPlanError.expired}
            completed+=1
            switch action {
            case .press(let n):try await surface.press(n)
            case .set(let n,let value):try await surface.set(n,value:value)
            case .scroll(let n,let down):try await surface.scroll(n,down:down)
            case .wait(let target):
                let until=min(lifetime,ContinuousClock.now.advanced(by:waitBudget))
                repeat {
                    try currentRevision()
                    let observed=try await sample()
                    try currentRevision()
                    result=observed
                    if observed.sample.matches(target) {break}
                    if .now>=until {break}
                    try await Task.sleep(for:.milliseconds(100))
                } while true
                let met=result?.sample.matches(target) == true
                let source=result?.sample.text.split(separator:"\n").contains(where:{$0.hasPrefix("OCR ")}) == true
                    ? "Window text":"AX text"
                receipts.append(source+(met ? " found":" absent after wait"))
                continue
            }
            receipts.append(action.label+" delivered")
            receipt=receipts.joined(separator:", ")
            try currentRevision()
        }
        if result==nil {
            try await Task.sleep(for:.milliseconds(75))
            try currentRevision()
            result=try await sample()
        }
        try currentRevision()
        guard let final=result else {throw WindowPlanError.invalid}
        let change=Self.changed(from:prior.sample,to:final.sample)
        let mutated=actions.contains {if case .wait=$0 {return false};return true}
        if mutated {
            unchanged=change ? nil : actions
            awaitingChange=change ? nil:prior.sample
        }
        receipt=(receipts+[change ? "window changed":"no change observed"]).joined(separator:", ")
        current=final
        return final
    }
    var needsEvidence:Bool {awaitingChange != nil}
}
