import Testing
import Foundation
import CryptoKit
import CoreGraphics
import ImageIO
import AssistantCore

@Test func eachReactionHasItsOwnCompleteFrame() throws {
    let folder = URL(fileURLWithPath:#filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("App/Resources")
    var seen = Set<Data>()
    #expect(CompanionReaction.allCases.count == 12)
    #expect(CompanionReaction.at(12) == .smile)
    #expect(CompanionReaction.at(0).rect(width:100,height:100) == nil)
    for sheet in ["MoonReactions","CloudReactions"] {
        let url = folder.appendingPathComponent(sheet + ".png")
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL,nil))
        let atlas = try #require(CGImageSourceCreateImageAtIndex(source,0,nil))
        for i in 1...12 {
            let pose = CompanionReaction.at(i)
            let rect = try #require(pose.rect(width:atlas.width,height:atlas.height))
            let tile = try #require(atlas.cropping(to:rect))
            let n = 96
            let context = try #require(CGContext(data:nil,width:n,height:n,bitsPerComponent:8,
                bytesPerRow:n*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(tile,in:CGRect(x:0,y:0,width:n,height:n))
            let buffer = try #require(context.data)
            let bytes = Data(bytes:buffer,count:n*n*4)
            let opaque = stride(from:3,to:bytes.count,by:4).filter { bytes[$0] > 180 }.count
            #expect(opaque > n*n/4 && opaque < n*n*3/4)
            #expect(seen.insert(Data(SHA256.hash(data:bytes))).inserted)
        }
    }
    #expect(seen.count == 24)
}

@Test func welcomeUsesLocalClockAtBothBoundaries() throws {
    var calendar = Calendar(identifier:.gregorian)
    calendar.timeZone = try #require(TimeZone(identifier:"Asia/Kolkata"))
    for (hour,minute,night) in [(0,0,true),(5,59,true),(6,0,false),(17,59,false),(18,0,true),(23,59,true)] {
        let local = DateComponents(year:2026,month:12,day:16,hour:hour,minute:minute)
        let date = try #require(calendar.date(from:local))
        #expect(SkyLayout.night(at:date,calendar:calendar) == night)
    }
}

@Test func settingsGrowWithAvailableSpace() {
    let compact = SkyLayout(size:CGSize(width:600,height:440))
    let normal = SkyLayout(size:CGSize(width:728,height:662))
    let wide = SkyLayout(size:CGSize(width:1360,height:1040))
    #expect(compact.mascot > 1)
    #expect(normal.mascot >= 1.25)
    #expect(wide.mascot > normal.mascot)
    #expect(wide.scale > normal.scale)
    #expect(wide.sidebarSize > normal.sidebarSize)
    #expect(compact.sidebarSize >= 32)
    let ultra = SkyLayout(size:CGSize(width:3440,height:1440))
    #expect(normal.columns == 1 && ultra.columns == 2)
    let columnWidth = (3440 - 2 * ultra.sideInset - ultra.sidebarSize - 120) / 2
    #expect(columnWidth > 800 && columnWidth < 1150)
}

@Test func bothWelcomeMarksAreHighResolution() throws {
    let folder = URL(fileURLWithPath:#filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("App/Resources")
    for name in ["CloudMark","MoonMark"] {
        let url = folder.appendingPathComponent(name + ".png")
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL,nil))
        let art = try #require(CGImageSourceCreateImageAtIndex(source,0,nil))
        #expect(art.width >= 1024 && art.width == art.height)
    }
}
