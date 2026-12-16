import AssistantCore
import ApplicationServices
import Foundation

/// A menu belongs to the process, not to a particular text field. Attach
/// commands only to a confirmed main window, and never post keys into the
/// user's current application to make an inactive one work.
@MainActor final class WindowMenuSurface:WindowSurface {
    private let target:WindowWorkspace.Choice
    private let driver:WindowWorkspace
    private var offered:[LiveMenu.Item]=[]
    private var goal=""
    static let menuStart=4001
    init(_ target:WindowWorkspace.Choice) {
        self.target=target
        self.driver=WindowWorkspace(target)
    }
    func focusSearch(_ request:String) {goal=request}
    static func options(_ items:[LiveMenu.Item],pid:pid_t,goal:String)->[LiveMenu.Item] {
        let valid=items.filter { $0.pid==pid && $0.backgroundEligible }
        let best=LiveMenu.choices(valid,pid:pid,goal:goal,includeBindings:true)
        guard goal.isEmpty else {return best}
        return Array(valid.filter{$0.binding != nil}.prefix(16))
    }
    func readWindow() async throws -> WindowSample {
        offered=[]
        let terms=goal
        async let inventory=LiveMenu.read(pid:target.pid,goal:terms)
        let snapshot=try await driver.readWindow()
        let menu=await inventory
        try Task.checkCancellation()
        guard driver.hasMainMenu else {return snapshot}
        offered=Self.options(menu,pid:target.pid,goal:goal)
        guard !offered.isEmpty else {return snapshot}
        let labels=offered.enumerated().map { i,item in
            "[#\(Self.menuStart+i)] Menu "+String(reflecting:item.route)+(item.checked ? " checked":"")+" (press)"
        }.joined(separator:"\n")
        return .init(image:snapshot.image,text:labels+"\n"+snapshot.text,size:snapshot.size)
    }
    func press(_ index:Int) async throws {
        if index<Self.menuStart {return try await driver.press(index)}
        let num=index-Self.menuStart
        guard offered.indices.contains(num) else {throw WindowPlanError.expired}
        let item=offered[num]
        try await driver.performMainWindowMenu {
            try LiveMenu.pressBehind(item,pid:self.target.pid)
        }
        offered=[]
    }
    func set(_ index:Int,value:String) async throws {
        guard index<Self.menuStart else {throw WindowPlanError.invalid}
        try await driver.set(index,value:value)
    }
    func scroll(_ index:Int,down:Bool) async throws {
        guard index<Self.menuStart else {throw WindowPlanError.invalid}
        try await driver.scroll(index,down:down)
    }
    func close() {offered=[];goal="";driver.close()}
}
