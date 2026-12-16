#if SWIFT_PACKAGE
import Foundation
import Testing
import CoreVideo
import ImageIO
@testable import DesktopAssistant
@testable import AssistantCore

struct MotionContextTests {
    private func raster(_ patch:Bool) throws -> CVPixelBuffer {
        var pixels:CVPixelBuffer?
        let options=[kCVPixelBufferIOSurfacePropertiesKey:[:] as CFDictionary] as CFDictionary
        let status=CVPixelBufferCreate(kCFAllocatorDefault,384,240,kCVPixelFormatType_32BGRA,options,&pixels)
        #expect(status==kCVReturnSuccess)
        let image=try #require(pixels)
        CVPixelBufferLockBaseAddress(image,[])
        defer {CVPixelBufferUnlockBaseAddress(image,[])}
        let row=CVPixelBufferGetBytesPerRow(image)
        let ptr=try #require(CVPixelBufferGetBaseAddress(image))
        memset(ptr,255,row*240)
        if patch {
            for y in 60..<98 {
                let words=ptr.advanced(by:y*row).assumingMemoryBound(to:UInt32.self)
                for x in 96..<140 {words[x]=0xffbb4466}
            }
        }
        return image
    }
    @Test func aShortTransitionBetweenTwoIdenticalViewsIsRetained() throws {
        let encoder=MotionJPEGEncoder()
        let still=try raster(false), event=try raster(true)
        let a=try #require(encoder.encode(still))
        let b=try #require(encoder.encode(event))
        let last=try #require(encoder.encode(still))
        let sigA=try #require(ScreenMoment.signature(a)),sigB=try #require(ScreenMoment.signature(b))
        let current=try #require(ScreenMoment.signature(last))
        #expect(!ScreenMoment.different(sigA,current))
        #expect(ScreenMoment.different(sigA,sigB))
        let first=ScreenMoment(jpeg:a,stamp:1.05,signature:sigA)
        let second=ScreenMoment(jpeg:b,stamp:1.5,signature:sigB)
        let duplicate=ScreenMoment(jpeg:b,stamp:1.73,signature:sigB)
        let tooLate=ScreenMoment(jpeg:b,stamp:2.8,signature:sigB)
        let input=[first,second,duplicate,tooLate]
        #expect(ScreenMoment.fitting([first,second],current:300,limit:300+b.count).map(\.stamp)==[1.5])
        #expect(ScreenMoment.fitting([first,second],current:300,limit:300).isEmpty)
        #expect(ScreenMoment.choose(input,before:2,now:current).map(\.stamp)==[1.05,1.73])
        #expect(ScreenMoment.choose([first],before:2,now:current).isEmpty)
        #expect(ScreenMoment.choose(input,before:5,now:current).isEmpty)
        #expect(ScreenMoment.choose(input,before:1,now:current).isEmpty)
        #expect(ScreenMoment.choose([second],before:1.53,now:current).isEmpty)
        #expect(encoder.videoFrames+encoder.stillFrames==3)
        print("Motion JPEG test, VideoToolbox \(encoder.videoFrames), ImageIO \(encoder.stillFrames)")
        for image in [a,b,last] {
            let source=try #require(CGImageSourceCreateWithData(image as CFData,nil))
            let decoded=try #require(CGImageSourceCreateImageAtIndex(source,0,nil))
            #expect(decoded.width==384 && decoded.height==240)
        }
    }
    @Test func httpAndWebSocketBothSendTheCurrentImageLast() throws {
        let pictures=(1...3).map{Data([255,216,UInt8($0),255,217])}
        func trial(_ earlier:[Data],image:Data?) -> TextTrial {
            TextTrial(model:"fixture",text:"Check motion",speed:"Standard",effort:nil,
                      image:image,agentInstructions:"Describe",earlierImages:earlier)
        }
        let request=trial(Array(pictures.prefix(2)),image:pictures[2])
        let http=try request.payload()
        let (payload,_)=try AgentConnection.message(request,previous:nil,tree:"")
        let socket=try #require(JSONSerialization.jsonObject(with:payload) as? [String:Any])
        for body in [socket,http] {
            let input=try #require(body["input"] as? [[String:Any]])
            let content=try #require(input.first?["content"] as? [[String:String]])
            #expect(content.compactMap{$0["image_url"]}==pictures.map{"data:image/jpeg;base64,"+$0.base64EncodedString()})
        }
        #expect(throws:ComposerFailure.invalid){try trial(pictures,image:pictures[2]).payload()}
        #expect(throws:ComposerFailure.invalid){try trial([pictures[0]],image:nil).payload()}
        #expect(throws:ComposerFailure.invalid){try trial([Data([0])],image:pictures[1]).payload()}
    }
    @Test func revocationEndsCollection() async {
        let sink=MotionFrames()
        #expect(sink.active)
        sink.revoke()
        #expect(!sink.active)
        let frames=await sink.earlier(than:1,image:Data())
        #expect(frames.isEmpty)
    }
}
#endif
