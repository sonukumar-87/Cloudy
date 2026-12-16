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

/// A native computer game announces the side to move in its window title.
/// Only the side and turn leave the AX actor. Player names stay in the app.
struct ChessTurn: Sendable, Equatable {
    let player:String
    let side:String
    let result:String?
    var waiting:Bool { result == nil && player != side }
    init?(_ title:String) {
        let label=title.lowercased().split(whereSeparator:\.isWhitespace).joined(separator:" ")
        guard let suffix=label.split(separator:"|").last else {return nil}
        if suffix.contains(" - computer (") {player="white"}
        else if suffix.trimmingCharacters(in:.whitespaces).hasPrefix("computer - ") {player="black"}
        else {return nil}
        if suffix.contains("(white wins") {side="";result="white";return}
        if suffix.contains("(black wins") {side="";result="black";return}
        if suffix.contains("(draw") || suffix.contains("(stalemate") {side="";result="draw";return}
        result=nil
        if label.contains("(white to move") {side="white"}
        else if label.contains("(black to move") {side="black"}
        else {return nil}
    }
}

struct WindowSample: Sendable {
    let image:Data
    let text:String
    let size:CGSize
    // Populated only by the verified AX tree. Never infer actions from
    // strings in a menu, an OCR result or a model response.
    var squares:[Int:String] = [:]
    var chessTurn:ChessTurn?

    /// Row numbers change when Chess replaces a virtual button. Verify the
    /// piece and both coordinates, even when the reply is already visible.
    struct Transfer: Sendable {
        let from:String, to:String, piece:String
        init?(_ actions:[WindowOperation], in view:WindowSample) {
            guard actions.count == 2, case .press(let a)=actions[0], case .press(let b)=actions[1],
                  let origin=view.squares[a]?.lowercased(),let target=view.squares[b]?.lowercased(),
                  let comma=origin.lastIndex(of:",") else {return nil}
            from=String(origin.suffix(2))
            to=String(target.suffix(2))
            piece=String(origin[..<comma]).trimmingCharacters(in:.whitespaces)
        }
        func visible(in view:WindowSample)->Bool {
            guard view.squares.count==64 else {return false}
            let labels=Set(view.squares.values.map{$0.lowercased()})
            guard labels.contains(from) else {return false}
            if labels.contains(piece+", "+to) {return true}
            if (piece=="white pawn" && to.last=="8") || (piece=="black pawn" && to.last=="1") {
                return ["queen","rook","bishop","knight"].contains {
                    labels.contains(String(piece.dropLast(4))+$0+", "+to)
                }
            }
            return false
        }
    }

    func boardMove(_ actions:[WindowOperation]) throws -> Bool {
        guard !squares.isEmpty, actions.contains(where:{
            if case .press(let n) = $0 {return squares[n] != nil}
            return false
        }) else {return false}
        guard actions.count == 2, case .press(let from) = actions[0], case .press(let to) = actions[1],
              from != to, squares[from] != nil, squares[to] != nil else {throw WindowPlanError.invalid}
        return true
    }

    func positionChanged(from prior:WindowSample) -> Bool {
        squares.count == 64 && prior.squares.count == 64 && Set(squares.values) != Set(prior.squares.values)
    }

    func gainedPiece(on side:String,since earlier:WindowSample)->Bool {
        guard squares.count==64,earlier.squares.count==64 else {return false}
        let old=Set(earlier.squares.values.map{$0.lowercased()})
        return squares.values.contains { raw in
            let label=raw.lowercased()
            return label.hasPrefix(side+" ") && !old.contains(label)
        }
    }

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
    fileprivate static let draftRows=CodingUserInfoKey(rawValue:"Cloudy.visibleEmptyDrafts")!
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
        case "set" where fields == ["type","index","value"]:
            let row=try index()
            if let drafts=decoder.userInfo[Self.draftRows] as? Set<Int>,drafts.contains(row),
               let value=try? c.decode(String.self,forKey:.value),value.contains("\n") {
                try WindowWorkspacePolicy.checkDraft(value)
                self = .set(row,value)
            } else {
                self = .set(row,try shortText(.value,limit:4096))
            }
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
    var controlIndex:Int? {
        switch self {
        case .press(let i), .set(let i,_), .scroll(let i,_): i
        case .wait: nil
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
        for (offset,operation) in actions.enumerated() {
            switch operation {
            case .wait where offset != actions.count-1: throw WindowPlanError.invalid
            case .press(let n) where n >= 4001:
                // A menu can change the app's main document. Never leave a
                // second mutation queued against the old recipient.
                guard offset == 0 else {throw WindowPlanError.invalid}
                if actions.count > 1 {
                    guard actions.count == 2, case .wait = actions[1] else {throw WindowPlanError.invalid}
                }
            case .scroll(let n,_) where n >= 4001, .set(let n,_) where n >= 4001:
                throw WindowPlanError.invalid
            default: break
            }
        }
    }
    static func parse(_ raw:String) throws -> Self {
        try parse(raw,draftRows:[])
    }
    /// Keep the bridge and context-free parser strict. Only the background
    /// planner has both the response and the numbered live control rows.
    static func generated(_ raw:String,rows:String) throws -> Self {
        guard raw.contains("\\n") || raw.lowercased().contains("\\u000a") else {return try parse(raw)}
        let drafts=Set(rows.split(separator:"\n").compactMap { row -> Int? in
            guard row.hasPrefix("[#"),let end=row.firstIndex(of:"]"),
                  row[end...].hasPrefix("] AXTextArea "),
                  row.hasSuffix(" value=\"\" (set)") else {return nil}
            return Int(row[..<end].dropFirst(2))
        })
        return try parse(raw,draftRows:drafts)
    }
    private static func parse(_ raw:String,draftRows:Set<Int>) throws -> Self {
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
        let decoder=JSONDecoder()
        if !draftRows.isEmpty {decoder.userInfo[WindowOperation.draftRows]=draftRows}
        if Set(object.keys)==["actions"],let payload=object["actions"],
           let a=try? decoder.decode([WindowOperation].self,from:JSONSerialization.data(withJSONObject:payload,options:.fragmentsAllowed)) {
            try check(a)
            return .init(actions:a,finish:nil,message:"")
        }
        guard Set(object.keys)==["finish","message"],let result=object["finish"] as? String,let kind=Conclusion(rawValue:result),
              let message=object["message"] as? String,!message.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              message.utf8.count<=4096,LogRedactor.clean(message)==message else {throw WindowPlanError.invalid}
        return .init(actions:[],finish:kind,message:message)
    }
}

/// One failed MCP call, without indices, arguments or window content. Attempts
/// count calls to the surface. An acknowledgement does not prove a UI change.
struct WindowActionReceipt:Encodable,Sendable {
    enum State:String,Encodable,Sendable {case refused,partial,uncertain}
    let state:State
    let attempted:Int
    let acknowledged:Int

    // A second client can enter the same batch while the first awaits a press.
    // Keep the counters on the bridge task, never on the shared window.
    @TaskLocal static var current:Progress?
    @MainActor final class Progress {
        var attempted=0
        var acknowledged=0
        var uncertain=false

        var failure:WindowActionReceipt {
            let state:State = uncertain ? .uncertain : (acknowledged > 0 ? .partial : .refused)
            return WindowActionReceipt(state:state,attempted:attempted,acknowledged:acknowledged)
        }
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
    private var awaitingMove:WindowSample.Transfer?
    private var hasBoard=false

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
    func menuPlan(for request:String)->String? {(surface as? WindowMenuSurface)?.menuPlan(for:request)}
    func rankMenus(for request:String) {(surface as? WindowMenuSurface)?.focusSearch(request)}
    var compactPictures:Bool {(surface as? WindowMenuSurface)?.usesCompactPictures==true}
    func startLocalMatch() {(surface as? WindowMenuSurface)?.startLocalMatch()}
    func opponentStillPlaying() async throws -> Bool {
        try check()
        guard let window=surface as? WindowMenuSurface else {return false}
        do {return try await window.computerThinking()}
        catch WindowWorkspace.Failure.stale {return false}
    }
    func check() throws {
        try Task.checkCancellation()
        guard !closed else {throw WindowPlanError.unknown}
        guard .now < lifetime else {throw WindowPlanError.timeout}
    }
    private func sample() async throws -> View {
        try check()
        // A move animation can straddle both AX scans. Restart the read on
        // the original pinned surface, never the input or the model call.
        let end=min(lifetime,ContinuousClock.now.advanced(by:.seconds(4)))
        let value:WindowSample
        while true {
            do {
                let next=try await surface.readWindow()
                if hasBoard && next.squares.count != 64 && next.chessTurn != nil {
                    throw WindowWorkspace.Failure.stale
                }
                value=next
                break
            } catch WindowWorkspace.Failure.stale where hasBoard && .now < end {
                try await Task.sleep(for:.milliseconds(220))
                try check()
            }
        }
        if value.squares.count == 64 {hasBoard=true}
        try check()
        if let earlier=awaitingChange,
           (awaitingMove?.visible(in:value) ?? Self.changed(from:earlier,to:value)) {
            awaitingChange=nil
            awaitingMove=nil
            unchanged=nil
        }
        return View(sample:value)
    }
    private static func changed(from prior:WindowSample,to current:WindowSample)->Bool {
        // A different search term can change the list of suggested commands
        // without changing the window. Never count that as action evidence.
        let comparablePixels = !prior.image.isEmpty && !current.image.isEmpty
        func contents(_ text:String)->[Substring] {
            text.split(separator:"\n").filter {
                !$0.contains("] Menu ") && (comparablePixels || $0.hasPrefix("[#"))
            }
        }
        let pixelsChanged = comparablePixels && prior.image != current.image
        return pixelsChanged || contents(prior.text) != contents(current.text)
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
    func apply(_ actions:[WindowOperation],snapshot:UUID,exposedRows:Set<Int>?=nil,beforeAction:() async throws -> Void = {},
               valid:()->Bool = {true}) async throws -> View {
        func mutate(_ operation:() async throws -> Void) async throws {
            let progress=WindowActionReceipt.current
            progress?.attempted+=1
            do {
                try await operation()
                progress?.acknowledged+=1
            } catch {
                // Unknown errors, including cancellation inside a surface
                // operation, cannot establish that delivery was refused.
                switch error {
                case WindowPlanError.unsupported,WindowPlanError.expired,WindowPlanError.invalid,
                     WindowWorkspace.Failure.unsupported,WindowWorkspace.Failure.blocked,
                     WindowWorkspace.Failure.permissions,WindowWorkspace.Failure.foreground,
                     WindowWorkspace.Failure.busy,WindowWorkspace.Failure.limit:break
                default:progress?.uncertain=true
                }
                throw error
            }
        }
        func currentRevision() throws {
            try check()
            guard valid() else {throw WindowPlanError.revised}
        }
        try currentRevision()
        guard !busy else {throw WindowPlanError.inUse}
        guard let prior=current,prior.id==snapshot,prior.date.duration(to:.now) < .seconds(45) else {throw WindowPlanError.expired}
        try WindowPlan.check(actions)
        guard completed+actions.count<=allowance else {throw WindowPlanError.limit}
        let move=try prior.sample.boardMove(actions)
        let transfer=WindowSample.Transfer(actions,in:prior.sample)
        if move && transfer == nil {throw WindowPlanError.invalid}
        let boardWait = !prior.sample.squares.isEmpty && actions == [.wait("board change")]
        let mutations=actions.filter {if case .wait=$0 {return false};return true}
        guard unchanged != mutations else {throw WindowPlanError.noChange}
        // Spend the snapshot before awaiting AX work. Concurrent clients
        // cannot replay a batch, including when the connection disappears.
        busy=true
        current=nil
        defer {busy=false}
        if let exposedRows,!actions.compactMap(\.controlIndex).allSatisfy(exposedRows.contains) {
            throw WindowPlanError.expired
        }
        var result:View?
        var receipts=[String]()
        receipt=""
        for action in actions {
            try await beforeAction()
            try currentRevision()
            guard prior.date.duration(to:.now) < .seconds(45) else {throw WindowPlanError.expired}
            completed+=1
            switch action {
            case .press(let n):try await mutate {try await surface.press(n)}
            case .set(let n,let value):try await mutate {try await surface.set(n,value:value)}
            case .scroll(let n,let down):try await mutate {try await surface.scroll(n,down:down)}
            case .wait(let target):
                let until=min(lifetime,ContinuousClock.now.advanced(by:waitBudget))
                var met=false
                repeat {
                    try currentRevision()
                    let observed=try await sample()
                    try currentRevision()
                    result=observed
                    met = boardWait ? observed.sample.positionChanged(from:prior.sample) : observed.sample.matches(target)
                    if met {break}
                    if .now>=until {break}
                    try await Task.sleep(for:.milliseconds(boardWait ? 250 : 100))
                } while true
                if boardWait {
                    receipts.append(met ? "board position changed" : "still waiting for a board change")
                    continue
                }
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
            // Give local AX controls an early chance to confirm. A slow
            // paint gets another observation without repeating input.
            let quick = (surface as? WindowMenuSurface)?.usesCompactPictures == true && !move
            try await Task.sleep(for:.milliseconds(quick ? 16:75))
            try currentRevision()
            result=try await sample()
            if quick,let early=result,!Self.changed(from:prior.sample,to:early.sample) {
                try await Task.sleep(for:.milliseconds(60))
                try currentRevision()
                result=try await sample()
            }
            if let transfer, prior.sample.chessTurn != nil {
                let until=min(lifetime,ContinuousClock.now.advanced(by:.seconds(2)))
                while let observed=result, !transfer.visible(in:observed.sample), .now < until {
                    try currentRevision()
                    try await Task.sleep(for:.milliseconds(180))
                    try currentRevision()
                    result=try await sample()
                }
            }
        }
        try currentRevision()
        guard let final=result else {throw WindowPlanError.invalid}
        let change = transfer?.visible(in:final.sample) ?? (boardWait ? final.sample.positionChanged(from:prior.sample)
                                       : Self.changed(from:prior.sample,to:final.sample))
        if !mutations.isEmpty {
            unchanged=change ? nil : mutations
            awaitingMove=change ? nil:transfer
            awaitingChange=change ? nil:prior.sample
        }
        receipt=(receipts+[change ? "window changed":"no change observed"]).joined(separator:", ")
        if let transfer {
            receipt=transfer.from+" to "+transfer.to+(change ? " verified" : " not verified. Inspect the current position and choose a different legal move.")
            if !change {receipt+=" no change observed"}
        }
        current=final
        return final
    }
    var needsEvidence:Bool {awaitingChange != nil}
}
