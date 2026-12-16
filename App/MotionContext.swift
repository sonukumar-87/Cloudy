import AppKit
import AssistantScreenText
import Carbon
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox
import os
@preconcurrency import ScreenCaptureKit

/// Motion JPEG keeps every frame independently usable by an image API.
/// The encoder is owned by one serial output queue. No file, audio track,
/// full-resolution history or background recording is created.
final class MotionJPEGEncoder {
    private var session:VTCompressionSession?
    private var dimensions=CGSize.zero
    private var serial:Int64=0
    private var fallback=false
    private(set) var videoFrames=0
    private(set) var stillFrames=0

    private func prepare(_ pixels:CVPixelBuffer) {
        let width=CVPixelBufferGetWidth(pixels),height=CVPixelBufferGetHeight(pixels)
        let size=CGSize(width:width,height:height)
        guard size != dimensions else {return}
        if let session {VTCompressionSessionInvalidate(session)}
        session=nil
        dimensions=size
        fallback=false
        let code=VTCompressionSessionCreate(allocator:kCFAllocatorDefault,width:Int32(width),height:Int32(height),
            codecType:kCMVideoCodecType_JPEG,encoderSpecification:nil,imageBufferAttributes:nil,compressedDataAllocator:nil,
            outputCallback:nil,refcon:nil,compressionSessionOut:&session)
        guard code==noErr,let session else {fallback=true;return}
        VTSessionSetProperty(session,key:kVTCompressionPropertyKey_RealTime,value:kCFBooleanTrue)
        VTSessionSetProperty(session,key:kVTCompressionPropertyKey_Quality,value:0.58 as CFNumber)
        if VTCompressionSessionPrepareToEncodeFrames(session) != noErr {fallback=true}
    }

    func encode(_ pixels:CVPixelBuffer)->Data? {
        prepare(pixels)
        if !fallback,let session {
            serial+=1
            let result=OSAllocatedUnfairLock<Data?>(initialState:nil)
            let time=CMTime(value:serial,timescale:8)
            let status=VTCompressionSessionEncodeFrame(session,imageBuffer:pixels,
                presentationTimeStamp:time,duration:CMTime(value:1,timescale:8),
                frameProperties:nil,infoFlagsOut:nil) { code,_,sample in
                guard code==noErr,let buffer=sample?.dataBuffer else {return}
                let count=CMBlockBufferGetDataLength(buffer)
                guard count>4,count<=196_608 else {return}
                var data=Data(count:count)
                let copied=data.withUnsafeMutableBytes { raw in
                    CMBlockBufferCopyDataBytes(buffer,atOffset:0,dataLength:count,destination:raw.baseAddress!)
                }
                guard copied==noErr,data.starts(with:[0xff,0xd8]) else {return}
                let frame=data
                result.withLock{$0=frame}
            }
            if status==noErr,VTCompressionSessionCompleteFrames(session,untilPresentationTimeStamp:time)==noErr,
               let data=result.withLock({$0}) {videoFrames+=1;return data}
            fallback=true
        }
        // ImageIO produces the same independently decodable input on Macs
        // that decline a JPEG session for a particular pixel layout.
        var output:CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(pixels,options:nil,imageOut:&output)==noErr,let output else {return nil}
        let data=NSMutableData()
        guard let destination=CGImageDestinationCreateWithData(data,UTType.jpeg.identifier as CFString,1,nil) else {return nil}
        CGImageDestinationAddImage(destination,output,[kCGImageDestinationLossyCompressionQuality:0.58] as CFDictionary)
        guard CGImageDestinationFinalize(destination),data.length>4,data.length<=196_608 else {return nil}
        stillFrames+=1
        return data as Data
    }
    deinit {if let session {VTCompressionSessionInvalidate(session)}}
}

struct ScreenMoment:Sendable {
    let jpeg:Data
    let stamp:Double
    let signature:[UInt8]

    // Compare a tiny spatial color map, not JPEG bytes or file size.
    // The tile rule retains a short event confined to one small region.
    static func signature(_ jpeg:Data)->[UInt8]? {
        guard let source=CGImageSourceCreateWithData(jpeg as CFData,nil),
              let small=CGImageSourceCreateThumbnailAtIndex(source,0,[
                kCGImageSourceCreateThumbnailFromImageAlways:true,
                kCGImageSourceCreateThumbnailWithTransform:true,
                kCGImageSourceThumbnailMaxPixelSize:128
              ] as CFDictionary) else {return nil}
        var pixels=[UInt8](repeating:0,count:96*60*4)
        let success=pixels.withUnsafeMutableBytes { raw in
            guard let context=CGContext(data:raw.baseAddress,width:96,height:60,bitsPerComponent:8,bytesPerRow:96*4,
                    space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue) else {return false}
            context.interpolationQuality = .medium
            context.draw(small,in:CGRect(x:0,y:0,width:96,height:60))
            return true
        }
        return success ? pixels:nil
    }
    static func different(_ a:[UInt8],_ b:[UInt8])->Bool {
        guard a.count==96*60*4,b.count==a.count else {return false}
        var changed=0
        var local=[Int](repeating:0,count:12*8)
        for p in 0..<(96*60) {
            let i=p*4
            let delta=abs(Int(a[i])-Int(b[i]))+abs(Int(a[i+1])-Int(b[i+1]))+abs(Int(a[i+2])-Int(b[i+2]))
            if delta>126 {
                changed+=1
                let index=(p/96/8)*12+(p%96/8)
                local[index]+=1
                if local[index]>=12 || changed>=110 {return true}
            }
        }
        return false
    }
    static func choose(_ history:[Self],before current:Double,now:[UInt8])->[Self] {
        var picked=[Self]()
        var newer=now
        var later=current
        // Walk backwards so an A / B / A transition keeps both edges.
        for frame in history.reversed() {
            guard current-frame.stamp<=2.0,later-frame.stamp>=0.075,
                  different(newer,frame.signature) else {continue}
            picked.append(frame)
            later=frame.stamp
            newer=frame.signature
            if picked.count==2 {break}
        }
        return picked.reversed()
    }
    static func fitting(_ earlier:[Self],current:Int,limit:Int=4*1024*1024)->[Self] {
        var remaining=limit-current
        var result=[Self]()
        for frame in earlier.suffix(2).reversed() where frame.jpeg.count<=remaining {
            result.append(frame)
            remaining-=frame.jpeg.count
        }
        return result.reversed()
    }
}

/// SCStream delivers at most eight independent frames per second. Every
/// task owns its sink. Revocation drops in-flight callbacks and past samples.
final class MotionFrames:NSObject,SCStreamOutput,SCStreamDelegate,@unchecked Sendable {
    let queue=DispatchQueue(label:"cloudy.motion.frames",qos:.utility)
    private let encoder=MotionJPEGEncoder()
    private struct Storage {var active=true;var frames:[ScreenMoment]=[]}
    private let storage=OSAllocatedUnfairLock(initialState:Storage())
    var active:Bool {storage.withLock{$0.active}}
    #if DEBUG
    var samples:[ScreenMoment] {storage.withLock{$0.frames}}
    func counts() async -> (Int,Int) {
        await withCheckedContinuation { done in
            queue.async {done.resume(returning:(self.encoder.videoFrames,self.encoder.stillFrames))}
        }
    }
    #endif
    func revoke(){storage.withLock{$0.active=false;$0.frames.removeAll()}}
    func stream(_ stream:SCStream,didStopWithError error:Error){revoke()}
    func stream(_ stream:SCStream,didOutputSampleBuffer sample:CMSampleBuffer,of type:SCStreamOutputType) {
        guard type == .screen,sample.isValid,let pixels=sample.imageBuffer,
              let info=(CMSampleBufferGetSampleAttachmentsArray(sample,createIfNecessary:false) as? [[SCStreamFrameInfo:Any]])?.first,
              let raw=info[.status] as? Int,SCFrameStatus(rawValue:raw) == .complete,
              storage.withLock({$0.active}) else {return}
        // SCStream timestamps are in the host clock domain. Translate to
        // the screenshot clock so a sample delayed on the output queue
        // can't masquerade as an event after a later screenshot.
        let stamp=ProcessInfo.processInfo.systemUptime -
            (CMClockGetTime(CMClockGetHostTimeClock()).seconds - sample.presentationTimeStamp.seconds)
        guard stamp.isFinite else {return}
        guard !IsSecureEventInputEnabled(),CGPreflightScreenCaptureAccess() else {revoke();return}
        guard let jpeg=encoder.encode(pixels),let hash=ScreenMoment.signature(jpeg) else {return}
        storage.withLock { state in
            guard state.active else {return}
            state.frames.removeAll {stamp-$0.stamp>2}
            if state.frames.count>=16 {state.frames.removeFirst()}
            state.frames.append(.init(jpeg:jpeg,stamp:stamp,signature:hash))
        }
        // ScreenCaptureKit may stop emitting complete samples when a
        // picture becomes static. Expire old frames even without new input.
        queue.asyncAfter(deadline:.now()+2) { [weak self] in
            let now=ProcessInfo.processInfo.systemUptime
            self?.storage.withLock {state in state.frames.removeAll{now-$0.stamp>=2}}
        }
    }
    @concurrent func earlier(than time:Double,image:Data) async ->[ScreenMoment] {
        let frames=storage.withLock{$0.frames}
        guard !frames.isEmpty,let current=ScreenMoment.signature(image) else {return []}
        let picked=ScreenMoment.choose(frames,before:time,now:current)
        return storage.withLock({$0.active}) ? picked:[]
    }
}

@MainActor final class DesktopMotion {
    private var stream:SCStream?
    private var sink:MotionFrames?
    private var lease:FocusLease?
    private var display:CGDirectDisplayID?
    private var bounds:CGRect?
    private var setup:Task<Void,Never>?
    private var monitor:NSObjectProtocol?
    func reset() {
        sink?.revoke()
        sink=nil
        setup?.cancel()
        setup=nil
        if let stream {stream.stopCapture(completionHandler:{_ in})}
        if let monitor {NSWorkspace.shared.notificationCenter.removeObserver(monitor)}
        monitor=nil
        stream=nil
        lease=nil
        display=nil
        bounds=nil
    }
    static func configuration(width:Int,height:Int)->SCStreamConfiguration {
        let config=SCStreamConfiguration()
        let scale=min(1,Double(384)/Double(max(width,height)))
        config.width=max(2,Int(Double(width)*scale)/2*2)
        config.height=max(2,Int(Double(height)*scale)/2*2)
        config.minimumFrameInterval=CMTime(value:1,timescale:8)
        config.queueDepth=3
        config.showsCursor=false
        config.captureMicrophone=false
        config.capturesAudio=false
        config.pixelFormat=kCVPixelFormatType_32BGRA
        return config
    }
    func attach(to frame:inout AgentFrame) async {
        guard frame.ax.lease.window != 0,frame.space.displayID != 0 else {reset();return}
        if lease != frame.ax.lease || display != frame.space.displayID || bounds != frame.space.bounds || sink?.active != true {
            reset()
            let next=MotionFrames()
            sink=next
            lease=frame.ax.lease
            display=frame.space.displayID
            bounds=frame.space.bounds
            frame.motionEnabled=true
            let displayID=frame.space.displayID, pid=frame.ax.lease.pid
            monitor=NSWorkspace.shared.notificationCenter.addObserver(forName:NSWorkspace.didActivateApplicationNotification,
                                                                     object:nil,queue:.main) { [weak self,weak next] _ in
                next?.revoke()
                Task { @MainActor in if let self,self.sink === next {self.reset()} }
            }
            setup=Task { [weak self] in
                do {
                    let content=try await SCShareableContent.excludingDesktopWindows(false,onScreenWindowsOnly:true)
                    guard let self,!Task.isCancelled,self.sink === next,CGPreflightScreenCaptureAccess(),
                          let display=content.displays.first(where:{$0.displayID==displayID}),
                          let active=try? AgentCapture.foreground(),active.processIdentifier==pid,
                          display.width>0,display.height>0 else {next.revoke();return}
                    let ownPID=ProcessInfo.processInfo.processIdentifier
                    let bundle=Bundle.main.bundleIdentifier
                    func ours(_ app:SCRunningApplication) -> Bool {
                        app.processID==ownPID || (bundle != nil && app.bundleIdentifier==bundle)
                    }
                    let own=content.applications.filter{ours($0)}
                    let filter:SCContentFilter
                    if own.contains(where:{$0.processID==ownPID}) {
                        filter=SCContentFilter(display:display,excludingApplications:own,exceptingWindows:[])
                    } else {
                        let others=content.applications.filter{!ours($0)}
                        guard !others.isEmpty else {next.revoke();return}
                        filter=SCContentFilter(display:display,including:others,exceptingWindows:[])
                    }
                    let config=Self.configuration(width:display.width,height:display.height)
                    let stream=SCStream(filter:filter,configuration:config,delegate:next)
                    try stream.addStreamOutput(next,type:.screen,sampleHandlerQueue:next.queue)
                    self.stream=stream
                    try await stream.startCapture()
                    if Task.isCancelled || self.sink !== next {try? await stream.stopCapture()}
                } catch {next.revoke()}
            }
            return
        }
        guard let sink else {return}
        let picked=await sink.earlier(than:frame.time,image:frame.image)
        guard self.sink === sink,sink.active,!Task.isCancelled,CGPreflightScreenCaptureAccess(),!IsSecureEventInputEnabled() else {return}
        frame.motionEnabled=true
        frame.recent=ScreenMoment.fitting(picked,current:frame.image.count)
    }
}
