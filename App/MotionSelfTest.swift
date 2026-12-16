#if DEBUG
import AppKit
import CoreMedia
@preconcurrency import ScreenCaptureKit

/// The stream can only target this process's temporary color panel.
/// No desktop capture, microphone, API or user window participates.
@MainActor enum MotionSelfTest {
    static func run() async -> Int32 {
        guard CGPreflightScreenCaptureAccess() else {print("No screen permission");return 2}
        let frame=CGRect(x:75,y:75,width:384,height:240)
        let panel=NSPanel(contentRect:frame,styleMask:[.nonactivatingPanel,.borderless],backing:.buffered,defer:false)
        panel.isReleasedWhenClosed=false
        panel.hidesOnDeactivate=false
        panel.hasShadow=false
        panel.ignoresMouseEvents=true
        panel.isOpaque=true
        panel.backgroundColor = .white
        let holder=NSView(frame:CGRect(origin:.zero,size:frame.size))
        holder.wantsLayer=true
        panel.contentView=holder
        let box=NSView(frame:NSRect(x:72,y:91,width:64,height:56))
        box.wantsLayer=true
        box.layer?.backgroundColor=NSColor.systemIndigo.cgColor
        holder.addSubview(box)
        panel.orderBack(nil)
        panel.displayIfNeeded()
        defer {panel.orderOut(nil);panel.close()}
        let sink=MotionFrames()
        defer {sink.revoke()}
        do {
            let content=try await SCShareableContent.excludingDesktopWindows(false,onScreenWindowsOnly:false)
            let own=ProcessInfo.processInfo.processIdentifier
            guard let window=content.windows.first(where:{
                $0.windowID==CGWindowID(panel.windowNumber) && $0.owningApplication?.processID==own
            }) else {print("Missing test window");return 3}
            let filter=SCContentFilter(desktopIndependentWindow:window)
            let options=DesktopMotion.configuration(width:384,height:240)
            guard !options.capturesAudio,!options.captureMicrophone,!options.showsCursor else {return 4}
            let stream=SCStream(filter:filter,configuration:options,delegate:sink)
            try stream.addStreamOutput(sink,type:.screen,sampleHandlerQueue:sink.queue)
            try await stream.startCapture()
            for x in [72,72,187,187,104,104,72,72] {
                box.setFrameOrigin(.init(x:x,y:91))
                holder.needsDisplay=true
                panel.displayIfNeeded()
                try? await Task.sleep(for:.milliseconds(170))
            }
            try await stream.stopCapture()
            let (video,fallback)=await sink.counts()
            let frames=sink.samples
            guard let last=frames.last else {print("FAIL no complete samples");return 5}
            let now=ProcessInfo.processInfo.systemUptime
            let earlier=await sink.earlier(than:now,image:last.jpeg)
            let lag=Int((now-last.stamp)*1000)
            print("Motion frames",frames.count,"VideoToolbox",video,"ImageIO",fallback,"context",earlier.count,"age ms",lag)
            sink.revoke()
            let erased=sink.samples.isEmpty && !sink.active
            guard frames.count>=3,frames.count<=16,earlier.count==2,earlier[0].stamp<earlier[1].stamp,
                  lag>=0,lag<2000,erased else {print("FAIL sequence");return 6}
            print("PASS own window only, moving region detected, two earlier images, sound off, memory released")
            return 0
        } catch {print("FAIL motion check",(error as NSError).code);return 7}
    }
}
#endif
