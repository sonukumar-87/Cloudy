#if SWIFT_PACKAGE
import Foundation
import Testing
@preconcurrency import ApplicationServices
@testable import AssistantScreenText

struct EditorStyleTests {
    private typealias Styles = WindowText.Styles
    private let underline = NSAttributedString.Key(kAXUnderlineTextAttribute.takeUnretainedValue() as String)
    private let font = NSAttributedString.Key(kAXFontTextAttribute.takeUnretainedValue() as String)

    private func face(_ name:String,size:Any = 12) -> NSDictionary {
        [kAXFontNameKey.takeUnretainedValue() as String:name,
         kAXFontSizeKey.takeUnretainedValue() as String:size]
    }

    @Test func stylesAreIndependentOfTextEqualityAndRendering() throws {
        let selection = NSRange(location:0,length:2)
        let plain = try #require(WindowText.Editor(value:"ab",selection:selection))
        let styled = try #require(WindowText.Editor(value:"ab",selection:selection,
            styles:Styles(bold:true,italic:nil,underline:false,pointSize:12.5)))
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
            return NSAttributedString(string:sample,attributes:[underline:1,font:face("Times-Roman")])
        }
        for (role,length) in [("AXTextArea",0),("AXTextField",256),("AXSecureTextField",2),("AXTextArea",257)] {
            let editor = try #require(WindowText.Editor(value:value,selection:.init(location:2,length:length)))
            #expect(Styles.proof(for:editor,role:role,read:read) == nil)
        }
        #expect(reads.isEmpty)
        let range = NSRange(location:2,length:256)
        let editor = try #require(WindowText.Editor(value:value,selection:range))
        let styles = Styles.proof(for:editor,role:"AXTextArea",read:read)
        #expect(styles?.underline == true)
        #expect(styles?.pointSize == 12)
        #expect(reads == [range])
    }

    @Test func missingMalformedAndStaleAttributesProveNothing() throws {
        let editor = try #require(WindowText.Editor(value:"xÅz",selection:.init(location:1,length:1)))
        func proof(_ text:String,_ attributes:[NSAttributedString.Key:Any]) -> Styles? {
            Styles.proof(for:editor,role:"AXTextArea") { _ in NSAttributedString(string:text,attributes:attributes) }
        }
        #expect(Styles.proof(for:editor,role:"AXTextArea",read:{_ in nil}) == nil)
        #expect(proof("xÅz",[underline:1]) == nil)
        #expect(proof("\u{212B}",[underline:1,font:face("Times-BoldItalic")]) == nil)
        #expect(proof("Å",[:]) == nil)
        for bad:Any in [true,-1,3,1.5,"1"] {
            // Foundation interns equal attribute dictionaries. Keep NSNumber(1)
            // from replacing the boolean before the decoder can inspect it.
            let kind = NSAttributedString.Key("FixtureValueType")
            let sample = NSAttributedString(string:"Å",attributes:[underline:bad,kind:String(reflecting:type(of:bad))])
            if bad is Bool {
                let stored = try #require(sample.attribute(underline,at:0,effectiveRange:nil) as? NSNumber)
                #expect(CFGetTypeID(stored) == CFBooleanGetTypeID())
            }
            #expect(Styles.proof(for:editor,role:"AXTextArea",read:{_ in sample}) == nil,Comment(rawValue:String(describing:bad)))
        }
        let missing = proof("Å",[font:face("CloudyMissingFace-BoldItalic"),underline:0])
        #expect(missing == Styles(bold:nil,italic:nil,underline:false,pointSize:12))
        let noSize = [kAXFontNameKey.takeUnretainedValue() as String:"Times-BoldItalic"]
        let incomplete = proof("Å",[font:noSize,underline:2])
        #expect(incomplete == Styles(bold:nil,italic:nil,underline:true))
        for bad:Any in [true,false,0,-2,"12",Double.nan,Double.infinity,-Double.infinity] {
            let invalid = proof("Å",[font:face("Times-BoldItalic",size:bad),underline:0])
            #expect(invalid == Styles(bold:nil,italic:nil,underline:false))
        }
    }

    @Test func eachTraitRequiresAgreementAcrossAllRuns() throws {
        let editor = try #require(WindowText.Editor(value:"abc",selection:.init(location:0,length:3)))
        let text = NSMutableAttributedString(string:"abc",attributes:[font:face("Times-BoldItalic"),underline:1])
        func proof() -> Styles? { Styles.proof(for:editor,role:"AXTextArea") { _ in text } }
        #expect(proof() == Styles(bold:true,italic:true,underline:true,pointSize:12))
        let middle = NSRange(location:1,length:1)
        text.setAttributes([font:face("Times-Bold"),underline:9],range:middle)
        #expect(proof() == Styles(bold:true,italic:nil,underline:true,pointSize:12))
        text.addAttribute(underline,value:0,range:middle)
        #expect(proof() == Styles(bold:true,italic:nil,underline:nil,pointSize:12))
        text.removeAttribute(underline,range:middle)
        #expect(proof() == Styles(bold:true,italic:nil,underline:nil,pointSize:12))
        text.addAttribute(font,value:face("Times-Bold",size:12.5),range:middle)
        #expect(proof() == Styles(bold:true,italic:nil,underline:nil))
        text.removeAttribute(font,range:middle)
        #expect(proof() == nil)
        text.setAttributes([font:face("Times-Roman"),underline:0],range:editor.selection)
        #expect(proof() == Styles(bold:false,italic:false,underline:false,pointSize:12))
    }

    @Test func sizeCanBeTheOnlyUniformAttribute() throws {
        let editor = try #require(WindowText.Editor(value:"abc",selection:.init(location:0,length:3)))
        let sizeOnly = [kAXFontSizeKey.takeUnretainedValue() as String:10.25]
        let text = NSMutableAttributedString(string:"abc",attributes:[font:sizeOnly])
        let middle = NSRange(location:1,length:1)
        func proof() -> Styles? { Styles.proof(for:editor,role:"AXTextArea") { _ in text } }
        text.addAttribute(font,value:face("Times-Bold",size:10.25),range:middle)
        #expect(proof() == Styles(bold:nil,italic:nil,underline:nil,pointSize:10.25))
        for size:Any in [10.2501,true,"10.25",0,Double.infinity] {
            text.addAttribute(font,value:face("Times-Bold",size:size),range:middle)
            #expect(proof() == nil)
        }
        text.removeAttribute(font,range:middle)
        #expect(proof() == nil)
    }
}
#endif
