import Foundation
import os
import AssistantScreenText

/// One relative font change on the original selection. Only the editor
/// knows the size of a step, so the readback proves direction, not a delta.
struct SelectionSize {
    let lease:FocusLease
    let editor:WindowText.Editor
    private let bundleID:String?
    private enum Direction:String {case larger = "Bigger", smaller = "Smaller"}
    private let direction:Direction
    var menuTitle:String {direction.rawValue}
    private let issued=OSAllocatedUnfairLock(initialState:false)

    // Recognize the request even when an incomplete menu scan or a mixed
    // selection prevents construction of a verified operation.
    static func recognizes(_ goal:String,in frame:AgentFrame)->Bool {
        guard let host=frame.bundleID.flatMap(NativeShortcut.Host.init(rawValue:)),!host.browser else {return false}
        return request(goal) != nil
    }

    init?(goal:String,frame:AgentFrame) {
        guard let direction=Self.request(goal),frame.menuComplete,
              let editor=LocalTextEdit.focused(frame),editor.selection.length>0,
              editor.styles?.pointSize != nil else {return nil}
        self.lease=frame.ax.lease
        self.editor=editor
        self.bundleID=frame.bundleID
        self.direction=direction
    }

    // Consume the whole instruction in order. A size or direction somewhere
    // in a sentence doesn't establish what is to be resized.
    private static func request(_ goal:String)->Direction? {
        guard let tokens=NativeShortcut.words(goal),let verb=tokens.first else {return nil}
        let raw=goal.trimmingCharacters(in:.whitespaces).lowercased()
        guard !raw.dropLast().contains(where:{".!?".contains($0)}),
              raw.last != "?" || ["can you ","could you ","would you ","will you "].contains(where:raw.hasPrefix)
        else {return nil}
        var words=tokens.dropFirst()
        func take(_ choices:String...)->Bool {
            guard let next=words.first,choices.contains(next) else {return false}
            words=words.dropFirst()
            return true
        }
        func sizeNoun()->Bool {
            if take("font") {_=take("size");return true}
            return take("size")
        }
        func oneStep()->Bool {
            if take("a") {_=take("single")}
            else if !take("one","1") {return false}
            return take("step","size","level","increment","notch")
        }

        // A size noun can precede the selection or follow it, never both.
        _=take("only")
        _=take("the","my","this")
        let prefix=sizeNoun()
        if prefix {
            guard take("of","for","in","on") else {return nil}
            _=take("only")
            _=take("the","my","this")
        }
        if words.starts(with:["current","selection"]) {words=words.dropFirst()}
        let selection=take("selection")
        if !selection {
            _=take("currently")
            guard take("selected","highlighted"),take("text","word","words") else {return nil}
        }
        let explicitSize=prefix || sizeNoun()

        let direction:Direction
        switch verb {
        case "make":
            let amountFirst=words.first=="one" || words.first=="1" || words.first=="a"
            if amountFirst,!oneStep() {return nil}
            if take("larger","bigger") {direction = .larger}
            else if take("smaller") {direction = .smaller}
            else {return nil}
            if amountFirst {return words.isEmpty ? direction:nil}
        case "increase","decrease","reduce":
            guard explicitSize else {return nil}
            direction = verb=="increase" ? .larger:.smaller
        case "enlarge","shrink":
            // Growing or shrinking a bare selection can mean moving its ends.
            guard !selection || explicitSize else {return nil}
            direction = verb=="enlarge" ? .larger:.smaller
        default:return nil
        }
        if !words.isEmpty,!take("once") {
            _=take("by")
            guard oneStep() else {return nil}
        }
        return words.isEmpty ? direction:nil
    }

    private func current(in frame:AgentFrame)->WindowText.Styles? {
        guard frame.ax.lease==lease,frame.bundleID==bundleID,
              let current=LocalTextEdit.focused(frame),current==editor else {return nil}
        return current.styles
    }

    /// Claim a single row from this observation, even across copies of the
    /// request. A delayed or missing readback never authorizes a second press.
    func menu(in frame:AgentFrame)->Int? {
        guard frame.menuComplete,current(in:frame)==editor.styles else {return nil}
        let path=["Format","Font",direction.rawValue]
        func matches(_ item:LiveMenu.Item)->Bool {item.pid==lease.pid && item.path==path}
        let candidates=frame.menuItems.filter(matches)
        let rows=frame.offeredMenus.indices.filter {matches(frame.offeredMenus[$0])}
        guard candidates.count==1,let item=candidates.first,!item.checked,
              rows.count==1,let row=rows.first,
              (try? LiveMenu.select(String(row+1),in:frame.offeredMenus,pid:lease.pid))==item,
              item.binding==nil || LiveMenu.unambiguous(item,in:frame.menuItems,complete:true) else {return nil}
        return issued.withLock { used in
            guard !used else {return nil}
            used=true
            return row+1
        }
    }

    func confirmed(in frame:AgentFrame)->Bool {
        guard let before=editor.styles,let old=before.pointSize,
              let after=current(in:frame),let new=after.pointSize,
              after.bold==before.bold,after.italic==before.italic,after.underline==before.underline else {return false}
        return direction == .larger ? new > old : new < old
    }
}
