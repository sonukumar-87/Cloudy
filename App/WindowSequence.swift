import Foundation

/// A fixed keypad can keep all its buttons across presses, and an
/// operator can leave the display unchanged. Bind one closed
/// calculation, with an independent readback requirement at every boundary.
struct WindowSequence {
    let actions:[WindowOperation]
    let titles:[String]
    private let keypad:Keypad
    private let displays:[String]

    private enum Operator:CaseIterable {
        case add,subtract,multiply,divide

        var symbols:[String] {
            switch self {
            case .add: ["+"]
            case .subtract: ["-","−"]
            case .multiply: ["*","×"]
            case .divide: ["/","÷"]
            }
        }

        func result(_ a:Int,_ b:Int) -> Int? {
            switch self {
            case .add: a+b
            case .subtract: a-b
            case .multiply: a*b
            case .divide: b != 0 && a%b==0 ? a/b:nil
            }
        }
    }

    private static let digits=Set((0...9).map(String.init))

    // The wire limit leaves at most six input digits, so integer arithmetic
    // is exact. No rounding, locale guessing or tolerance for matching text.
    private static func trace(_ titles:[String]) -> [String]? {
        guard (4...8).contains(titles.count),titles.last=="=",
              let split=titles.firstIndex(where:{!digits.contains($0)}),
              let operation=Operator.allCases.first(where:{$0.symbols.contains(titles[split])}) else {return nil}
        let left=titles.prefix(split).joined(),right=titles.dropLast().dropFirst(split+1)
        guard right.allSatisfy(digits.contains),let a=Int(left),let b=Int(right.joined()),
              left.first != "0",right.first != "0",left != right.first,
              let result=operation.result(a,b),result != b,
              !Operator.allCases.contains(where:{$0 != operation && $0.result(a,b)==result}) else {return nil}

        // The operator is provisional. The next digit must start a new
        // number instead of appending to the first, and '=' must produce a
        // distinct result unique to this operation. Neither alone suffices.
        var values=["0"],entry=""
        for title in titles.dropLast() {
            if digits.contains(title) {
                entry+=title
                values.append(entry)
            } else {
                values.append(entry)
                entry=""
            }
        }
        return values+[String(result)]
    }

    /// Require a complete four-function keypad with a single read-only
    /// output. Group numbers are local to one scan. Only AX identities
    /// survive a repaint, including a display whose row was renumbered.
    private struct Keypad:Equatable {
        let displayID:Int
        let fieldLabel:String?
        let buttons:[String:Int]

        static func read(_ sample:WindowSample,exposed:String) -> (Keypad,String)? {
            let view=sample.readback
            guard view.complete,sample.squares.isEmpty,sample.chessTurn==nil else {return nil}
            let outputs=view.controls.filter { $0.value.role != "AXButton" }
            guard outputs.count==1,let (row,output)=outputs.first,output.enabled else {return nil}
            let value:String
            let label:String?
            if output.role=="AXTextField",let text=output.value,!output.label.isEmpty {
                value=text
                label=output.label
            } else if output.role=="AXStaticText",output.value==nil {
                value=output.label
                label=nil
            } else {return nil}
            let quote=WindowWorkspacePolicy.quoted
            let detail=output.value.map {" value="+quote($0)} ?? ""
            let line="[#\(row)] \(output.role) \(quote(output.label))\(detail) (read)"
            let lines=Set(exposed.split(separator:"\n"))
            guard lines.contains(Substring(line)) else {return nil}
            let window=view.windowBounds ?? CGRect(origin:.zero,size:sample.size)
            var buttons=[String:Int](),ids=Set<Int>()
            for (index,control) in view.controls {
                guard (1...4000).contains(index),ids.insert(control.id).inserted,
                      control.group==output.group else {return nil}
                if let box=control.bounds {
                    guard WindowWorkspacePolicy.valid(box),window.contains(box) else {return nil}
                }
                if index==row {continue}
                let press="[#\(index)] AXButton \(quote(control.label)) (press)"
                guard lines.contains(Substring(press)),control.enabled,control.value==nil,
                      buttons[control.label]==nil else {return nil}
                buttons[control.label]=control.id
            }
            let names=Set(buttons.keys)
            guard digits.isSubset(of:names),names.contains("="),
                  Operator.allCases.allSatisfy({!names.isDisjoint(with:$0.symbols)}) else {return nil}
            return (Keypad(displayID:output.id,fieldLabel:label,buttons:buttons),value)
        }
    }

    private static func press(_ title:String,in sample:WindowSample,exposed:String) -> WindowOperation? {
        guard let bound=LocalWindowPlanner.bindPress(titles:[title],to:sample,exposed:exposed,verified:0),
              let plan=try? WindowPlan.parse(bound.response),plan.actions.count==1,
              case .press(let row)=plan.actions[0],(1...4000).contains(row) else {return nil}
        return .press(row)
    }

    init?(titles:[String],sample:WindowSample,exposed:String) throws {
        guard titles.last=="=",let first=titles.first,Self.digits.contains(first),
              let (keypad,value)=Keypad.read(sample,exposed:exposed) else {return nil}
        // A recognised calculation with no observable proof must not start
        // as a sequence of ordinary navigation presses.
        guard let displays=Self.trace(titles),value==displays.first else {throw WindowPlanError.unsupported}
        if keypad.fieldLabel != nil,displays.contains(where:{WindowWorkspacePolicy.privateField($0)}) {
            throw WindowWorkspace.Failure.blocked
        }
        let actions=try titles.map { title in
            guard let press=Self.press(title,in:sample,exposed:exposed) else {throw WindowPlanError.expired}
            return press
        }
        try WindowPlan.check(actions)
        self.actions=actions
        self.titles=titles
        self.displays=displays
        self.keypad=keypad
    }

    // Only an unchanged, still-identical display may need more time to paint.
    // A different value, missing control or changed binding ends the batch.
    func ready(after count:Int,in sample:WindowSample,exposed:String) throws -> Bool {
        guard displays.indices.contains(count),
              let (current,value)=Keypad.read(sample,exposed:exposed),current==keypad else {
            throw WindowPlanError.expired
        }
        // Before starting, a changed display or any ambiguous destination
        // invalidates the whole plan. Later paints only need the next key.
        if count==0 {
            guard value==displays[0] else {throw WindowPlanError.expired}
            for index in actions.indices {
                guard Self.press(titles[index],in:sample,exposed:exposed)==actions[index] else {
                    throw WindowPlanError.expired
                }
            }
            return true
        }
        if count<actions.count,Self.press(titles[count],in:sample,exposed:exposed) != actions[count] {
            throw WindowPlanError.expired
        }
        if value==displays[count] {return true}
        if value==displays[count-1] {return false}
        throw WindowPlanError.noChange
    }
}
