import Foundation
import AssistantCore

/// The background driver has no access to DesktopInput, the clipboard or the
/// foreground planner. Every command names a control observed in this window.
@MainActor protocol WindowSurface: AnyObject {
    var usesCompactPictures:Bool {get}
    /// The exact menu row whose effect was verified during the last press.
    var verifiedMenu:Int? {get}
    func readWindow() async throws -> WindowSample
    // Nil requests an ordinary read. A failed ownership or privacy check
    // throws and must never be downgraded to a fallback.
    func readPressEvidence() async throws -> WindowSample?
    func press(_ index:Int) async throws
    func set(_ index:Int,value:String) async throws
    func scroll(_ index:Int,down:Bool) async throws
    func close()
}

extension WindowSurface {
    var usesCompactPictures:Bool {false}
    var verifiedMenu:Int? {nil}
    func readPressEvidence() async throws -> WindowSample? { nil }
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

/// Local, typed evidence from the pinned window. Nothing here is appended to
/// a prompt or receipt. A display row can be clipped, re-numbered or escaped.
struct WindowReadback: Sendable {
    struct Control: Sendable {
        let id:Int                 // stable while the AX object and parent survive
        let role:String
        let label:String
        var enabled=true
        var value:String?
        var number:Double?
        var group:Int?             // siblings within this observation only
        var bounds:CGRect?         // Global AX points. Never use image pixels for this test.
        // A hidden control loses its row number. This process-local hint
        // can veto a stale destination when it returns. A hash collision
        // can only postpone a press, never identify or authorize one.
        var buttonHash:Int?
    }
    var controls=[Int:Control]()  // keyed by the currently actionable row
    var complete=false
    var menus=[Int:String]()
    // A tab command has a structural receipt. A repaint or checkmark can
    // never substitute for the pinned browser's exact count increase.
    var newTabMenu:Int?
    var checked=Set<String>()
    var windowBounds:CGRect?

    // A checkbox setting needs a unique name and a binary AXValue. A
    // mixed state cannot predict the effect of one ordinary AXPress.
    func checkbox(_ row:Int) -> Control? {
        guard complete,(1...4000).contains(row),let box=controls[row],
              box.role=="AXCheckBox",box.enabled,box.number==0 || box.number==1,
              box.label.count<180 else {return nil}
        let name=LocalWindowPlanner.buttonName(box.label)
        guard !name.isEmpty,!controls.contains(where:{ key,other in
            key != row && (other.id==box.id ||
                (["AXButton","AXRadioButton","AXCheckBox"].contains(other.role) &&
                 LocalWindowPlanner.buttonName(other.label)==name))
        }) else {return nil}
        return box
    }

    // Compare the full typed value on this snapshot's recipient. A previously
    // written string, a row number from another view or rendered text can’t
    // establish that a proposed write would be redundant.
    func alreadySet(_ action:WindowOperation) -> Bool {
        guard case .set(let row,let value)=action,let field=controls[row],
              field.role=="AXTextField" || field.role=="AXTextArea" else {return false}
        return field.value?.utf8.elementsEqual(value.utf8)==true
    }

    // Only an independently verified shortcut can dispense with a fresh
    // menu checkmark. Acknowledgement alone never proves its effect.
    func canVerifyWithoutMenu(_ actions:[WindowOperation],verifiedMenu:Int?) -> Bool {
        guard complete,actions.count==1,case .press(let index)=actions[0] else {return false}
        if menus[index] != nil {return verifiedMenu==index}
        guard let button=controls[index] else {return false}
        return button.role=="AXButton" && button.enabled
    }

    func confirms(_ actions:[WindowOperation], in next:Self, checked target:Bool?=nil,verifiedMenu:Int?=nil,
                  literalField:LocalWindowPlanner.LiteralField?=nil) -> Bool {
        if let target {
            guard actions.count==1,case .press(let row)=actions[0],let old=checkbox(row),
                  old.number != (target ? 1:0),
                  let key=next.controls.first(where:{$0.value.id==old.id})?.key,
                  let live=next.checkbox(key),live.label.utf8.elementsEqual(old.label.utf8) else {return false}
            return live.number==(target ? 1:0)
        }
        if let newTabMenu {
            return complete && actions == [.press(newTabMenu)] && menus[newTabMenu] != nil && verifiedMenu==newTabMenu
        }
        let presses=actions.filter { if case .press=$0 {return true};return false }
        // One observed change cannot substantiate two deliveries to a row.
        guard !actions.isEmpty, Set(actions.compactMap(\.controlIndex)).count==actions.count else {return false}
        return actions.allSatisfy { action in
            guard let index=action.controlIndex else {return false}
            if case .press=action, let route=menus[index] {
                if verifiedMenu==index {return true}
                return !checked.contains(route) && next.checked.contains(route) &&
                    menus.values.filter{$0==route}.count==1 && next.menus.values.filter{$0==route}.count==1
            }
            guard let before=controls[index] else {return false}
            let after=next.controls.values.first { $0.id==before.id && $0.role==before.role }
            switch action {
            case .set(_,let value):
                // An editor can reuse the same AX object for a different
                // property. Row numbers may change, the property must not.
                guard let after,after.label.utf8.elementsEqual(before.label.utf8) else {return false}
                if let literalField {
                    let original=literalField.candidates(in:self)
                    guard complete,next.complete,before.value=="",value.utf8.elementsEqual(literalField.value.utf8),
                          original.count==1,original[index] != nil,
                          literalField.candidates(in:next).count==1 else {return false}
                }
                return (before.role=="AXTextField" || before.role=="AXTextArea") &&
                    before.value?.utf8.elementsEqual(value.utf8)==false &&
                    after.value?.utf8.elementsEqual(value.utf8)==true
            case .scroll(_,let down):
                guard before.role=="AXScrollBar",let old=before.number,let new=after?.number else {return false}
                return down ? new>old : new<old
            case .press:
                if before.role=="AXCheckBox" || before.role=="AXRadioButton" {
                    guard let old=before.number,let after,let new=after.number else {return false}
                    if before.role=="AXCheckBox",!after.label.utf8.elementsEqual(before.label.utf8) {return false}
                    return old != new && (before.role=="AXCheckBox" || new==1)
                }
                guard before.role=="AXButton" else {return false}
                if let after {
                    if before.enabled && !after.enabled {return true}
                    // A live elapsed time or unread count can be part of
                    // the button title. A digit change alone is insufficient.
                    if !after.label.isEmpty && Self.words(before.label) != Self.words(after.label) {return true}
                    return presses.count==1 && expectedStep(for:before)?.confirmed(in:next)==true
                }
                // A navigation can replace a whole page. Dropping a single
                // target, clipping the list or re-numbering it is insufficient.
                guard actions.count==1,complete,next.complete,!next.controls.isEmpty,
                      controls.values.filter({$0.role=="AXButton"}).count>=2 else {return false}
                let previous=Set(controls.values.map(\.id))
                let labels=Set(controls.values.map {Self.words($0.label)})
                let fresh=next.controls.values.filter { !previous.contains($0.id) }
                guard fresh.allSatisfy({!labels.contains(Self.words($0.label))}) else {return false}
                if fresh.count==next.controls.count {return true}

                // Persistent chrome can surround a replaced panel. Require
                // both a new heading and a new button, and the disappearance
                // of the pressed control and a heading from its own panel.
                guard let source=before.group,let destination=fresh.first?.group else {return false}
                let live=Set(next.controls.values.map(\.id))
                let gone=controls.values.filter { !live.contains($0.id) }
                func heading(_ item:Control)->Bool {
                    item.role=="AXStaticText" && !Self.words(item.label).isEmpty
                }
                return gone.allSatisfy{$0.group==source} && gone.contains(where:heading) &&
                    fresh.allSatisfy{$0.group==destination} && fresh.contains(where:heading) &&
                    fresh.contains{$0.role=="AXButton" && $0.enabled}
            case .wait: return false
            }
        }
    }

    private static func words(_ label:String)->[Substring] {
        label.lowercased().split { !$0.isLetter }
    }

    // A page can report a temporary title change and then roll back. Carry
    // only the expected counter state across the repaint, never the old view.
    struct ExpectedStep:Sendable {
        let buttonID:Int
        let action:String
        let counterID:Int
        let unit:String
        let value:Int

        func confirmed(in readback:WindowReadback)->Bool {
            guard let button=readback.controls.values.first(where:{$0.id==buttonID && $0.role=="AXButton"}),
                  button.enabled,button.label.lowercased()==action,
                  let current=readback.counter(for:button) else {return false}
            return current.id==counterID && current.name==unit && current.value==value
        }
    }

    func expectedStep(for button:Control)->ExpectedStep? {
        guard let delta=Self.step(button.label),let old=counter(for:button) else {return nil}
        let expected=old.value.addingReportingOverflow(delta)
        guard !expected.overflow else {return nil}
        return ExpectedStep(buttonID:button.id,action:button.label.lowercased(),
                            counterID:old.id,unit:old.name,value:expected.partialValue)
    }

    // Only an explicit numeric step has a predictable sibling result. Bind
    // one unambiguous counter before dispatch and require the same object,
    // quantity and exact unit step afterwards. No arbitrary changing number.
    private static func step(_ label:String)->Int? {
        switch label.lowercased() {
        case "increment","next": 1
        case "decrement","previous": -1
        default: nil
        }
    }
    private func counter(for button:Control)->(id:Int,name:String,value:Int)? {
        guard complete,let group=button.group else {return nil}
        let paging=["next","previous"].contains(button.label.lowercased())
        var result:(Int,String,Int)?
        for item in controls.values where item.group==group && item.role=="AXStaticText" {
            let parts=item.label.lowercased().split(whereSeparator:\.isWhitespace)
            guard parts.count>=2,let n=Int(parts[1]) else {continue}
            let name:String
            if paging {
                // A persistent navigation button needs a unique, stable
                // sibling ordinal with the same unit and total on both reads.
                guard parts.count==4,["page","step"].contains(parts[0]),parts[2]=="of",
                      let total=Int(parts[3]),n>0,n<=total else {continue}
                name="\(parts[0]) of \(total)"
            } else {
                guard parts.count==2,["count","counter","score"].contains(parts[0]) else {continue}
                name=String(parts[0])
            }
            guard result==nil else {return nil}
            result=(item.id,name,n)
        }
        return result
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
    var readback=WindowReadback()
    // Only reuse a literal-row check within the same immutable text snapshot.
    // Binding still checks the current typed control, clipping and exposure.
    private(set) var uniqueButtonGoal:String? = nil
    mutating func confirmButton(_ goal:String) -> Bool {
        guard LocalWindowPlanner.hasUniqueButton(goal:goal,rows:text) else {return false}
        uniqueButtonGoal=goal
        return true
    }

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
    case alreadySet, unconfirmedEdit, readOnly
    case invalid, expired, inUse, limit, noChange, unknown, missing, localOnly, foregroundVision, unsupported, revised
    var errorDescription:String? {
        switch self {
        case .alreadySet: "That field already has this value. I didn’t write it again."
        case .unconfirmedEdit: "I couldn’t verify the requested value in the original field."
        case .readOnly: "I stopped because the proposed action would change the window while answering a question."
        case .revised: "Task updated. Checking the window again."
        case .invalid: "I couldn’t read a window action. Check the model or adjust the task."
        case .expired: "This view changed. Observe the window again before acting."
        case .inUse: "An agent is already using this app. Choose another app or stop its task."
        case .limit: "This task reached its step limit."
        case .timeout: "Session ended at the time limit."
        case .capacity: "Four window agents are already working. Stop one to start another."
        case .noChange: "I sent the action, but I couldn’t verify what changed. I stopped without repeating it."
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
    // A constraint on one planner press. The MCP operation vocabulary
    // and the workspace's authorization for press remain unchanged.
    var checked:Bool?=nil
    @TaskLocal static var checkboxPress:(row:Int,on:Bool)?

    // Clip before redaction too. A shortened label must never pull additional
    // window content across the original planner boundary.
    static func completeRows(_ raw:String,limit:Int) -> String {
        if raw.utf8.count<=limit {return raw}
        let slice=raw.prefix(limit)
        if slice.endIndex==raw.endIndex {return raw}
        if raw[slice.endIndex]=="\n" {return String(slice)}
        guard let end=slice.lastIndex(of:"\n") else {return ""}
        return String(slice[..<end])
    }

    static func checkExposure(_ actions:[WindowOperation],rows:Set<Int>?) throws {
        guard let rows else {return}
        for action in actions {
            if let index=action.controlIndex,!rows.contains(index) {throw WindowPlanError.expired}
        }
    }

    // Swift String equality folds canonical equivalents. Only the requested
    // bytes may be sent, even if a planner supplies a normalized spelling.
    static func isSingleWrite(_ actions:[WindowOperation],row:Int,value:String) -> Bool {
        let changes=actions.filter { $0.controlIndex != nil }
        guard changes.count==1,case .set(let target,let text)=changes[0] else {return false}
        return target==row && text.utf8.elementsEqual(value.utf8)
    }

    static func check(_ actions:[WindowOperation]) throws {
        try checkWireShape(actions)
        // One observation can prove only one mutation per control. Validate
        // the entire plan before pacing can split it or a surface can act.
        var seen=Set<Int>()
        for operation in actions {
            if let row=operation.controlIndex,!seen.insert(row).inserted {throw WindowPlanError.invalid}
        }
    }

    // A well-formed but repeated operation is refused by the batch, where
    // the bridge can report zero attempts instead of closing the socket.
    static func checkWireShape(_ actions:[WindowOperation]) throws {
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
    static func generated(_ raw:String,rows:String,question:String?=nil) throws -> Self {
        // A one-key answer has no actions. Only normalize it for an
        // information request in the planner, never in the MCP parser.
        if let question,let first=SpokenInstruction(question).body.first,
           ["what","which","who","where","when","why","how"].contains(first),
           !AgentEvidence.hasMoreSteps(question),raw.utf8.count<=16_384,
           let object=try? JSONSerialization.jsonObject(with:Data(raw.utf8)) as? [String:Any],
           object.count==1,let answer=object["answer"] as? String {
            let normal=try JSONSerialization.data(withJSONObject:["finish":"answer","message":answer])
            return try parse(String(decoding:normal,as:UTF8.self))
        }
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
        if Set(object.keys)==["actions"],var payload=object["actions"] as? [[String:Any]] {
            var checked:Bool?
            if payload.count==1,let raw=payload[0].removeValue(forKey:"checked") {
                // JSONSerialization collapses duplicate keys. This fixed
                // shape has exactly four keys and no free-form strings.
                guard value.filter({$0==":"}).count==4,payload[0]["type"] as? String=="press",
                      let flag=raw as? NSNumber,CFGetTypeID(flag)==CFBooleanGetTypeID() else {throw WindowPlanError.invalid}
                checked=flag.boolValue
            }
            guard let a=try? decoder.decode([WindowOperation].self,from:JSONSerialization.data(withJSONObject:payload)),
                  checked==nil || (a.first?.controlIndex ?? 4001)<4001 else {throw WindowPlanError.invalid}
            try check(a)
            return .init(actions:a,finish:nil,message:"",checked:checked)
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
        var verificationOnly=false
    }
    private let surface:any WindowSurface
    private let lifetime:ContinuousClock.Instant
    private let waitBudget:Duration
    private(set) var current:View?
    private(set) var completed=0
    private(set) var verifiedPressCount=0
    private(set) var closed=false
    private(set) var busy=false
    private(set) var receipt=""
    private let allowance:Int
    private struct Pending {
        let before:WindowReadback
        let actions:[WindowOperation]
        let checked:Bool?
        let transfer:WindowSample.Transfer?
        let verifiedMenu:Int?
        let waitFor:String?
        let literalField:LocalWindowPlanner.LiteralField?
        var usePressEvidence=false
        func confirmed(in view:WindowSample)->Bool {
            if let transfer {return transfer.visible(in:view)}
            // A requested wait is an extra condition. It cannot substitute
            // for the effect of a press, write or scroll.
            if let waitFor,!view.matches(waitFor) {return false}
            return before.confirms(actions,in:view.readback,checked:checked,verifiedMenu:verifiedMenu,literalField:literalField)
        }
        var delivered:String {actions.map{$0.label+" delivered"}.joined(separator:", ")}
    }
    private var pending:Pending?
    private static let unverified="no change observed for the requested action. Effect unverified. Do not repeat."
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
        pending=nil
        surface.close()
    }
    func menuPlan(for request:String)->String? {(surface as? WindowMenuSurface)?.menuPlan(for:request)}
    func rankMenus(for request:String) {(surface as? WindowMenuSurface)?.focusSearch(request)}
    var compactPictures:Bool {surface.usesCompactPictures}
    var needsFullPicture:Bool {
        let menu=surface as? WindowMenuSurface
        return menu?.isNewTab != true && (compactPictures || menu?.usedNativeLookup==true)
    }
    func lookForButton(_ title:String?) {(surface as? WindowMenuSurface)?.lookForButton(title)}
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
        if pending?.usePressEvidence==true {
            let evidence=try await surface.readPressEvidence()
            try check()
            if let evidence,evidence.readback.complete,evidence.squares.isEmpty,
               evidence.chessTurn==nil,!WindowScreenText.sparse(evidence.text) {
                return View(sample:evidence,verificationOnly:true)
            }
            // Incomplete rows or a canvas need the ordinary observation,
            // including OCR privacy checks. Discard this read and keep all
            // later retries for the same press on the full path.
            pending?.usePressEvidence=false
        }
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
        return View(sample:value)
    }
    // Only a fresh observation of the original effect can release the latch.
    // Keep the same test across first paint, quick recheck, wait and observe.
    private func reconcile(_ sample:WindowSample) {
        guard let pending,pending.confirmed(in:sample) else {return}
        self.pending=nil
        if let transfer=pending.transfer {
            receipt=transfer.from+" to "+transfer.to+" verified"
        } else {
            // Count once where the original delivery is confirmed. A wait or
            // resumed observation can be the first read that proves it.
            if let checked=pending.checked {
                receipt=checked ? "Checkbox on verified":"Checkbox off verified"
            } else {
                if pending.actions.count==1,case .press=pending.actions[0] {verifiedPressCount+=1}
                receipt=pending.delivered+", window changed"
            }
        }
    }
    func observe() async throws -> View {
        try check()
        guard !busy else {throw WindowPlanError.inUse}
        busy=true
        current=nil
        defer {busy=false}
        let now=try await sample()
        reconcile(now.sample)
        if !now.verificationOnly {current=now}
        return now
    }
    func apply(_ actions:[WindowOperation],snapshot:UUID,checked:Bool?=nil,exposedRows:Set<Int>?=nil,directPress:Bool=false,earlyRead:Bool=false,
               literalField:LocalWindowPlanner.LiteralField?=nil,
               beforeAction:() async throws -> Void = {},valid:()->Bool = {true}) async throws -> View {
        func currentRevision() throws {
            try check()
            guard valid() else {throw WindowPlanError.revised}
        }
        try currentRevision()
        guard !busy else {throw WindowPlanError.inUse}
        guard let prior=current,prior.id==snapshot,prior.date.duration(to:.now) < .seconds(45) else {throw WindowPlanError.expired}
        try WindowPlan.check(actions)
        if let row=prior.sample.readback.newTabMenu,actions != [.press(row)] {
            throw WindowPlanError.unsupported
        }
        guard completed+actions.count<=allowance else {throw WindowPlanError.limit}
        let move=try prior.sample.boardMove(actions)
        let transfer=WindowSample.Transfer(actions,in:prior.sample)
        if move && transfer == nil {throw WindowPlanError.invalid}
        let boardWait = !prior.sample.squares.isEmpty && actions == [.wait("board change")]
        let mutations=actions.filter {if case .wait=$0 {return false};return true}
        if let literalField {
            guard let row=literalField.writableRow(in:prior.sample,exposed:prior.sample.text),
                  WindowPlan.isSingleWrite(mutations,row:row,value:literalField.value) else {throw WindowPlanError.expired}
        }
        let wasPending=needsEvidence
        if let pending,!mutations.isEmpty {
            // The board has its own legal-move recovery path. Compare
            // coordinates across observations. Otherwise observe or
            // wait first, even if a planner wraps the press in a new batch.
            guard let old=pending.transfer,let transfer,
                  old.from != transfer.from || old.to != transfer.to else {throw WindowPlanError.noChange}
        }
        // Spend the snapshot before awaiting AX work. Concurrent clients
        // cannot replay a batch, including when the connection disappears.
        busy=true
        current=nil
        defer {busy=false}
        try WindowPlan.checkExposure(actions,rows:exposedRows)
        if let checked {
            guard actions.count==1,case .press(let row)=actions[0],
                  let box=prior.sample.readback.checkbox(row) else {throw WindowPlanError.unsupported}
            // The model may have taken seconds. Do not invert a box the
            // user has since set, or follow a replacement into the same row.
            try await beforeAction()
            try currentRevision()
            let fresh=try await sample()
            try currentRevision()
            guard let live=fresh.sample.readback.checkbox(row),live.id==box.id,
                  live.label.utf8.elementsEqual(box.label.utf8) else {throw WindowPlanError.expired}
            if live.number==(checked ? 1:0) {
                receipt=checked ? "Checkbox already on, verified":"Checkbox already off, verified"
                current=fresh
                return fresh
            }
            guard live.number==box.number else {throw WindowPlanError.expired}
        }
        // Also protect explicit batch clients. Check the complete proposal
        // before its first dispatch, even if the redundant write is last.
        guard !mutations.contains(where:prior.sample.readback.alreadySet) else {throw WindowPlanError.alreadySet}
        var result:View?
        var receipts=[String]()
        var delivered=[WindowOperation]()
        func effect(_ sent:[WindowOperation])->Pending {
            let waitFor:String?
            if sent.count==mutations.count,case .wait(let target)=actions.last {waitFor=target}
            else {waitFor=nil}
            return Pending(before:prior.sample.readback,actions:sent,checked:checked,transfer:transfer,
                           verifiedMenu:surface.verifiedMenu,waitFor:waitFor,
                           literalField:literalField)
        }
        func mutate(_ action:WindowOperation,_ operation:() async throws -> Void) async throws {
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
                default:
                    progress?.uncertain=true
                    // Cancellation or an unconfirmed dispatch can straddle
                    // delivery. A stale AX target has its own preflight path.
                    if (error as? WindowWorkspace.Failure) != .stale {
                        pending=effect(delivered+[action])
                        receipt="Delivery uncertain. Observe again. Do not repeat."
                    }
                }
                throw error
            }
        }
        for action in actions {
            try await beforeAction()
            try currentRevision()
            if let literalField,case .set(let row,_)=action {
                // The planner or a speech hold can outlive the original form.
                // Recheck the whole field set without rebinding to a new row.
                let fresh=try await sample().sample
                // A caption can start during the additional observation.
                try await beforeAction()
                try currentRevision()
                guard literalField.writableRow(in:fresh,exposed:fresh.text)==row,
                      let old=prior.sample.readback.controls[row],let new=fresh.readback.controls[row],
                      old.id==new.id,old.role==new.role,
                      old.label.utf8.elementsEqual(new.label.utf8) else {throw WindowPlanError.expired}
            }
            guard prior.date.duration(to:.now) < .seconds(45) else {throw WindowPlanError.expired}
            completed+=1
            switch action {
            case .press(let n):
                try await mutate(action) {
                    try await WindowPlan.$checkboxPress.withValue(checked.map{(n,$0)}) {
                        try await surface.press(n)
                    }
                }
            case .set(let n,let value):try await mutate(action) {try await surface.set(n,value:value)}
            case .scroll(let n,let down):try await mutate(action) {try await surface.scroll(n,down:down)}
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
            // Install before cancellation, a failing next action or a
            // failed capture can interrupt verification of an accepted write.
            delivered.append(action)
            pending=effect(delivered)
            receipts.append(action.label+" delivered")
            receipt=(receipts+[Self.unverified]).joined(separator:", ")
            try currentRevision()
        }
        if prior.sample.readback.newTabMenu != nil {
            // performMainWindowMenu already read the pinned strip after
            // delivery. Consume that proof once without offering a new view.
            let receiptView=WindowSample(image:Data(),text:"",size:prior.sample.size)
            guard pending?.confirmed(in:receiptView)==true else {throw WindowWorkspace.Failure.uncertain}
            result=View(sample:receiptView,verificationOnly:true)
        }
        if result==nil {
            // Opt in only after a single deterministic press was accepted.
            // Keep the choice on its receipt through late paints, never on
            // the surface or a subsequent goal. A wait needs a full view.
            if directPress,!hasBoard,prior.sample.squares.isEmpty,prior.sample.chessTurn==nil,
               prior.sample.readback.canVerifyWithoutMenu(actions,verifiedMenu:pending?.verifiedMenu),
               !WindowScreenText.sparse(prior.sample.text) {
                pending?.usePressEvidence=true
            }
            // Give local AX controls an early chance to confirm. A slow
            // paint gets another observation without repeating input.
            let quick = (compactPictures || earlyRead) && !move
            try await Task.sleep(for:.milliseconds(quick ? 16:75))
            try currentRevision()
            result=try await sample()
            if quick,let early=result,pending?.confirmed(in:early.sample)==false {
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
        reconcile(final.sample)
        let change = pending==nil
        if !change {
            receipt=(receipts+[Self.unverified]).joined(separator:", ")
        } else if !mutations.isEmpty {
            if checked==nil {receipt=(receipts+["window changed"]).joined(separator:", ")}
        } else if wasPending {
            receipt=(receipts+[receipt]).joined(separator:", ")
        } else {
            // Finding text is a wait result, never evidence of a mutation.
            receipt=receipts.joined(separator:", ")
        }
        if let transfer {
            receipt=transfer.from+" to "+transfer.to+(change ? " verified" : " not verified. Inspect the current position and choose a different legal move.")
            if !change {receipt+=" no change observed"}
        }
        if !final.verificationOnly {current=final}
        return final
    }
    // Only an explicit user redirect starts another goal. Pausing, waiting
    // and changing the planner's proposed batch do not reset verification.
    func beginNewGoal() throws {
        guard !busy else {throw WindowPlanError.inUse}
        pending=nil
        verifiedPressCount=0
        receipt=""
    }
    var needsEvidence:Bool {pending != nil}
}
