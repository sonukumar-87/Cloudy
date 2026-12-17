#if SWIFT_PACKAGE
import Foundation
import Testing
@preconcurrency import ApplicationServices
@testable import AssistantScreenText

struct EditorStyleTests {
    private typealias Styles = WindowText.Styles
    private let underline = NSAttributedString.Key(kAXUnderlineTextAttribute.takeUnretainedValue() as String)
    private let font = NSAttributedString.Key(kAXFontTextAttribute.takeUnretainedValue() as String)

    private func face(_ name:String) -> NSDictionary {
        [kAXFontNameKey.takeUnretainedValue() as String:name,
         kAXFontSizeKey.takeUnretainedValue() as String:12]
    }

    @Test func stylesAreIndependentOfTextEqualityAndRendering() throws {
        let selection = NSRange(location:0,length:2)
        let plain = try #require(WindowText.Editor(value:"ab",selection:selection))
        let styled = try #require(WindowText.Editor(value:"ab",selection:selection,
            styles:Styles(bold:true,italic:nil,underline:false)))
        #expect(plain == styled)
        #expect(plain.styles != styled.styles)
        let bounds = CGRect(x:0,y:0,width:50,height:50)
        func render(_ editor:WindowText.Editor?) -> String {
            let row = WindowText.Node(path:"focus",role:"AXTextArea",label:"",state:"focused",bounds:bounds,editor:editor)
            let lease = FocusLease(pid:1,window:1,bounds:bounds,focus:2)
            return WindowText(lease:lease,nodes:[row],partial:false).render(bounds:bounds,pixels:bounds.size)
        }
        #expect(render(styled) == render(nil))
    }

    @Test func requestsOnlyTheBoundedTextAreaSelection() throws {
        let sample = String(repeating:"🦉",count:128)
        let value = "🦉"+sample+"z"
        var reads:[NSRange] = []
        func read(_ range:NSRange) -> NSAttributedString? {
            reads.append(range)
            return NSAttributedString(string:sample,attributes:[underline:1])
        }
        for (role,length) in [("AXTextArea",0),("AXTextField",256),("AXSecureTextField",2),("AXTextArea",257)] {
            let editor = try #require(WindowText.Editor(value:value,selection:.init(location:2,length:length)))
            #expect(Styles.proof(for:editor,role:role,read:read) == nil)
        }
        #expect(reads.isEmpty)
        let range = NSRange(location:2,length:256)
        let editor = try #require(WindowText.Editor(value:value,selection:range))
        #expect(Styles.proof(for:editor,role:"AXTextArea",read:read)?.underline == true)
        #expect(reads == [range])
    }

    @Test func missingMalformedAndStaleAttributesProveNothing() throws {
        let editor = try #require(WindowText.Editor(value:"xÅz",selection:.init(location:1,length:1)))
        func proof(_ text:String,_ attributes:[NSAttributedString.Key:Any]) -> Styles? {
            Styles.proof(for:editor,role:"AXTextArea") { _ in NSAttributedString(string:text,attributes:attributes) }
        }
        #expect(Styles.proof(for:editor,role:"AXTextArea",read:{_ in nil}) == nil)
        #expect(proof("xÅz",[underline:1]) == nil)
        #expect(proof("\u{212B}",[underline:1]) == nil)
        #expect(proof("Å",[:]) == nil)
        for bad:Any in [true,-1,3,1.5,"1"] {
            #expect(proof("Å",[underline:bad]) == nil)
        }
        let missing = proof("Å",[font:face("CloudyMissingFace-BoldItalic"),underline:0])
        #expect(missing == Styles(bold:nil,italic:nil,underline:false))
        let noSize = [kAXFontNameKey.takeUnretainedValue() as String:"Times-BoldItalic"]
        let incomplete = proof("Å",[font:noSize,underline:2])
        #expect(incomplete == Styles(bold:nil,italic:nil,underline:true))
    }

    @Test func eachTraitRequiresAgreementAcrossAllRuns() throws {
        let editor = try #require(WindowText.Editor(value:"abc",selection:.init(location:0,length:3)))
        let text = NSMutableAttributedString(string:"abc",attributes:[font:face("Times-BoldItalic"),underline:1])
        func proof() -> Styles? { Styles.proof(for:editor,role:"AXTextArea") { _ in text } }
        #expect(proof() == Styles(bold:true,italic:true,underline:true))
        let middle = NSRange(location:1,length:1)
        text.setAttributes([font:face("Times-Bold"),underline:9],range:middle)
        #expect(proof() == Styles(bold:true,italic:nil,underline:true))
        text.addAttribute(underline,value:0,range:middle)
        #expect(proof() == Styles(bold:true,italic:nil,underline:nil))
        text.removeAttribute(underline,range:middle)
        #expect(proof() == Styles(bold:true,italic:nil,underline:nil))
        text.removeAttribute(font,range:middle)
        #expect(proof() == nil)
        text.setAttributes([font:face("Times-Roman"),underline:0],range:editor.selection)
        #expect(proof() == Styles(bold:false,italic:false,underline:false))
    }
}
#endif
