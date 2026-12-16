#if DEBUG
import AppKit
import SwiftUI
import AssistantCore

/// Render only Cloudy's own settings with ephemeral defaults and no key
/// store, AX query, capture session or model. The panel stays off screen.
@MainActor enum AgentControlsPreview {
    private final class Ephemeral:UserDefaults {
        var values=[String:Data]()
        override func data(forKey key:String)->Data? {values[key]}
        override func set(_ value:Any?,forKey key:String) {values[key]=value as? Data}
    }
    private struct NoKeys:AgentCredentialStore {
        func load(_ id:AgentCredentialID) async throws -> String {throw CredentialIssue.missing}
        func save(_ value:String,for id:AgentCredentialID,replacing previous:AgentCredentialID?) async throws {throw CredentialIssue.missing}
        func remove(_ id:AgentCredentialID) async throws {throw CredentialIssue.missing}
    }
    private static func write<Content:View>(_ body:Content,name:String,size:CGSize,dark:Bool) async throws {
        let url=Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("Previews/Cloudy-"+name+".png")
        let view=NSHostingView(rootView:body.environment(\.colorScheme,dark ? .dark:.light)
                                .frame(width:size.width,height:size.height,alignment:.top))
        let panel=NSPanel(contentRect:CGRect(origin:.zero,size:size),styleMask:[.nonactivatingPanel,.borderless],backing:.buffered,defer:false)
        panel.isReleasedWhenClosed=false
        panel.appearance=NSAppearance(named:dark ? .darkAqua:.aqua)
        panel.contentView=view
        defer {panel.close()}
        panel.layoutIfNeeded()
        try await Task.sleep(for:.milliseconds(260))
        view.layoutSubtreeIfNeeded()
        guard let bitmap=view.bitmapImageRepForCachingDisplay(in:view.bounds) else {throw AgentFailure.invalid}
        view.cacheDisplay(in:view.bounds,to:bitmap)
        guard let bytes=bitmap.representation(using:.png,properties:[:]) else {throw AgentFailure.invalid}
        try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
        try bytes.write(to:url,options:.atomic)
        print(name,bitmap.pixelsWide,bitmap.pixelsHigh)
    }
    static func run() async ->Int32 {
        do {
            guard let prefs=Ephemeral(suiteName:UUID().uuidString) else {return 2}
            let store=SettingsStore(defaults:prefs)
            let profiles=AgentProfiles(owner:store.profile,defaults:prefs,credentials:NoKeys())
            let hub=AgentHub(store:store,profiles:profiles)
            let session=ComposerSession()
            session.hub=hub
            let model=AgentProfile(name:"On this Mac",baseURL:ModelService.ollama.base,model:"local-vision")
            try await profiles.save(model,newKey:nil)
            profiles.select(model.id)
            let screen=AgentPanel(hub:hub,session:session)
            for dark in [false,true] {
                let body=screen.padding(16).fontDesign(.rounded)
                    .foregroundStyle(SurfaceColors(dark ? .dark:.light).ink)
                    .frame(maxHeight:.infinity,alignment:.top)
                    .background(CloudBackdrop())
                try await write(body,name:dark ? "Agents-night":"Agents",
                                size:.init(width:dark ? 437:570,height:565),dark:dark)
            }
            try await write(AgentEditor(hub:hub,session:session,saved:nil),name:"Add-model",size:.init(width:478,height:535),dark:false)
            defer {hub.shutdown()}
            try hub.previewSharedWindows([.init(id:1,pid:-1,name:"Notes · Shopping list"),
                                          .init(id:2,pid:-2,name:"Preview · Exhibition guide")])
            let shared=AgentPanel(hub:hub,session:session).padding(16).fontDesign(.rounded)
                .foregroundStyle(SurfaceColors(.light).ink)
                .frame(maxHeight:.infinity,alignment:.top).background(CloudBackdrop())
            try await write(shared,name:"Window-group",size:.init(width:420,height:960),dark:false)
            return 0
        } catch {print("Failed to render agent controls");return 3}
    }
}
#endif
