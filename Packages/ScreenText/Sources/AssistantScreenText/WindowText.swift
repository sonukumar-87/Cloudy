import Foundation
import CoreText
// AXTextAttributedString publishes its constant keys as mutable C globals.
@preconcurrency import ApplicationServices

/// AX elements never cross the reader's executor. A lease contains only scalar
/// identity/geometry and a transient, non-reversible identity for this process.
public struct FocusLease: Equatable, Sendable {
    public let pid:pid_t
    public let window:Int
    public let bounds:CGRect?
    public let focus:Int
    public init(pid:pid_t,window:Int,bounds:CGRect?,focus:Int) {
        self.pid = pid; self.window = window; self.bounds = bounds; self.focus = focus
    }
    public func sameWindow(as other:FocusLease) -> Bool {
        pid == other.pid && window == other.window && bounds == other.bounds
    }
}
public struct WindowText:Sendable {
    /// A trait is known only when every run in the selection agrees.
    public struct Styles:Equatable,Sendable {
        public let bold,italic,underline:Bool?
        public let pointSize:Double?
        public init(bold:Bool?,italic:Bool?,underline:Bool?,pointSize:Double? = nil) {
            self.bold = bold
            self.italic = italic
            self.underline = underline
            self.pointSize = pointSize.flatMap { $0.isFinite && $0 > 0 ? $0:nil }
        }
    }
    /// Exact, transient readback. Never use the shortened display label for edits.
    public struct Editor:Sendable,Equatable {
        public let value:String
        public let selection:NSRange
        public let styles:Styles?
        public init?(value:String,selection:NSRange,styles:Styles? = nil) {
            guard value.utf8.count <= 4096 else {return nil}
            let count = value.utf16.count
            guard selection.location >= 0,selection.location <= count,
                  selection.length >= 0,selection.length <= count - selection.location,
                  Range(selection,in:value) != nil else {return nil}
            // Some Foundation versions accept a zero-length NSRange in the
            // middle of a surrogate pair. Require whole graphemes on both ends.
            if selection.location != count {
                var offset=0,start=false,end=false
                for character in value {
                    if offset==selection.location {start=true}
                    if offset==NSMaxRange(selection) {end=true;break}
                    if offset>NSMaxRange(selection) {return nil}
                    offset+=character.utf16.count
                }
                guard start,end || NSMaxRange(selection)==count else {return nil}
            }
            self.value = value
            self.selection = selection
            self.styles = styles
        }
        // Formatting can change independently of the text and selection.
        public static func == (lhs:Self,rhs:Self) -> Bool {
            // Canonically equivalent spellings can have different AX offsets.
            lhs.selection == rhs.selection && lhs.value.utf8.elementsEqual(rhs.value.utf8)
        }
    }
    public struct Node:Sendable {
        public let path:String
        public let role:String
        public let label:String
        public let state:String
        public let bounds:CGRect?
        let localID:UInt?
        public let editor:Editor?
        /// Global points of a single selected range, never the entire editor.
        public let selectionBounds:CGRect?
        public init(path:String,role:String,label:String,state:String,bounds:CGRect?,localID:UInt? = nil,editor:Editor? = nil,
                    selectionBounds:CGRect? = nil) {
            self.selectionBounds = selectionBounds
            self.localID = localID
            self.editor = editor
            self.path = path; self.role = role; self.label = label; self.state = state; self.bounds = bounds
        }
    }
    public let lease:FocusLease
    public let nodes:[Node]
    public let partial:Bool
    public init(lease:FocusLease,nodes:[Node],partial:Bool) {
        self.lease = lease; self.nodes = nodes; self.partial = partial
    }
    public func render(bounds:CGRect,pixels:CGSize,limit:Int = 12000,compact:Bool = false) -> String {
        guard !bounds.isEmpty, pixels.width > 0, pixels.height > 0 else { return "" }
        var result = partial ? "Partial AX tree\n" : ""
        guard result.utf8.count <= limit else { return "" }
        var order = Array(nodes.indices)
        if compact {
            // Keep original indices for AX dispatch, even when prioritizing
            // current focus and selected controls in the short snapshot.
            func rank(_ i:Int)->Int {
                let row = nodes[i]
                if row.state.contains("focused") || row.state.contains("selected") {return 0}
                if row.label.isEmpty {return 3}
                return row.state.contains("AXPress") ? 1 : 2
            }
            let ranks = nodes.indices.map(rank)
            order.sort{ranks[$0] < ranks[$1]}
        }
        for index in order {
            let node = nodes[index]
            var rect = ""
            if let frame = node.bounds {
                let visible = bounds.intersection(frame)
                if visible.isEmpty && !node.state.contains("focused") { continue }
                if !visible.isEmpty {
                    let values = [(visible.minX-bounds.minX)*pixels.width/bounds.width,
                                  (visible.minY-bounds.minY)*pixels.height/bounds.height,
                                  (visible.maxX-bounds.minX)*pixels.width/bounds.width,
                                  (visible.maxY-bounds.minY)*pixels.height/bounds.height]
                    rect = " [" + values.map{String(Int($0.rounded()))}.joined(separator:",") + "]"
                }
            }
            let label = compact ? String(node.label.prefix(96)) : node.label
            let suffix = compact ? "" : " path "+node.path
            let row = "#\(index+1) \(node.role) \(String(reflecting:label)) \(node.state)\(rect)\(suffix)\n"
            if result.utf8.count + row.utf8.count > limit { break }
            result += row
        }
        return result
    }
    public func changes(since old:WindowText?) -> String {
        guard let old,lease.sameWindow(as:old.lease) else { return "new window" }
        let prior = Dictionary(old.nodes.map{($0.path,$0)},uniquingKeysWith:{ a,_ in a })
        var keys = Set(prior.keys), diff:[String] = []
        for n in nodes {
            keys.remove(n.path)
            if let p = prior[n.path] {
                if n.label != p.label || n.role != p.role || n.state != p.state || n.bounds != p.bounds { diff.append("~"+n.path) }
            } else { diff.append("+"+n.path) }
        }
        if !partial { diff += keys.sorted().map{"-"+$0} }
        return diff.isEmpty ? "unchanged" : diff.prefix(64).joined(separator:" ")
    }
}

extension WindowText.Styles {
    private static let fontKey = NSAttributedString.Key(kAXFontTextAttribute.takeUnretainedValue() as String)
    private static let underlineKey = NSAttributedString.Key(kAXUnderlineTextAttribute.takeUnretainedValue() as String)
    private static let nameKey = kAXFontNameKey.takeUnretainedValue() as String
    private static let sizeKey = kAXFontSizeKey.takeUnretainedValue() as String

    // Core Text can match a family or display name when the requested face is
    // missing. Accept only an exact PostScript match with explicit traits.
    private static func fontTraits(_ font:NSDictionary?,size:Double?) -> CTFontSymbolicTraits? {
        guard let name = font?[nameKey] as? String,!name.isEmpty,!name.hasPrefix("."),
              let size,size.isFinite,size > 0 else {return nil}
        let request = CTFontDescriptorCreateWithAttributes([
            kCTFontNameAttribute as String:name,kCTFontSizeAttribute as String:size,
            kCTFontDownloadableAttribute as String:false
        ] as CFDictionary)
        guard let face = CTFontDescriptorCreateMatchingFontDescriptor(request,NSSet(object:kCTFontNameAttribute) as CFSet),
              let resolved = CTFontDescriptorCopyAttribute(face,kCTFontNameAttribute) as? String,
              resolved.utf8.elementsEqual(name.utf8),
              let traits = CTFontDescriptorCopyAttribute(face,kCTFontTraitsAttribute) as? NSDictionary,
              let flags = traits[kCTFontSymbolicTrait as String] as? NSNumber else {return nil}
        return CTFontSymbolicTraits(rawValue:flags.uint32Value)
    }
    private static func underlineStyle(_ attribute:Any?) -> Bool? {
        guard let number = attribute as? NSNumber,CFGetTypeID(number) == CFNumberGetTypeID(),
              let raw = UInt32(exactly:number) else {return nil}
        // Imported C enums can also represent unknown raw values. Compare
        // the numeric constants explicitly before claiming a style.
        switch raw {
        case AXUnderlineStyle.none.rawValue:return false
        case AXUnderlineStyle.single.rawValue,AXUnderlineStyle.thick.rawValue,AXUnderlineStyle.double.rawValue:return true
        default:return nil
        }
    }
    static func proof(for editor:WindowText.Editor,role:String,read:(NSRange)->NSAttributedString?) -> Self? {
        guard role == "AXTextArea",(1...256).contains(editor.selection.length),
              let range = Range(editor.selection,in:editor.value),
              let text = read(editor.selection),text.length == editor.selection.length,
              text.string.utf8.elementsEqual(editor.value[range].utf8) else {return nil}
        var result:Self?
        text.enumerateAttributes(in:NSRange(location:0,length:text.length)) { attributes,_,stop in
            // AX can report a size even for a private or unresolved font face.
            let font = attributes[fontKey] as? NSDictionary
            let size = (font?[sizeKey] as? NSNumber).flatMap {
                CFGetTypeID($0) == CFNumberGetTypeID() ? $0.doubleValue:nil
            }
            let traits = fontTraits(font,size:size)
            let run = Self(bold:traits?.contains(.traitBold),italic:traits?.contains(.traitItalic),
                           underline:underlineStyle(attributes[underlineKey]),pointSize:size)
            if let prior = result {
                result = Self(bold:prior.bold == run.bold ? prior.bold:nil,
                              italic:prior.italic == run.italic ? prior.italic:nil,
                              underline:prior.underline == run.underline ? prior.underline:nil,
                              pointSize:prior.pointSize == run.pointSize ? prior.pointSize:nil)
            } else {result = run}
            if result?.bold == nil,result?.italic == nil,result?.underline == nil,result?.pointSize == nil {
                result = nil
                stop.pointee = true
            }
        }
        return result
    }
}

public enum WindowReader {
    public enum Failure:LocalizedError {
        case access, sensitive, stale
        public var errorDescription:String? {
            switch self {
            case .access: "Allow Accessibility for Cloudy in System Settings."
            case .sensitive: "Control paused for private input. Finish that step yourself."
            case .stale: "The active window changed or stopped responding."
            }
        }
    }
    private static func values(_ node:AXUIElement,_ attrs:[String],forLease:Bool = false) -> [Any] {
        guard AXUIElementSetMessagingTimeout(node,forLease ? 0.22 : 0.065) == .success else { return [] }
        var result:CFArray?
        guard AXUIElementCopyMultipleAttributeValues(node,attrs as CFArray,[],&result) == .success,
              let array = result as? [Any],array.count == attrs.count else { return [] }
        return array
    }
    private static func element(_ item:Any) -> AXUIElement? {
        guard CFGetTypeID(item as CFTypeRef) == AXUIElementGetTypeID() else { return nil }
        return (item as! AXUIElement)
    }
    private static func frame(_ position:Any,_ dimensions:Any) -> CGRect? {
        guard CFGetTypeID(position as CFTypeRef) == AXValueGetTypeID(),
              CFGetTypeID(dimensions as CFTypeRef) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(position as! AXValue,.cgPoint,&origin),
              AXValueGetValue(dimensions as! AXValue,.cgSize,&size),
              origin.x.isFinite,origin.y.isFinite,size.width.isFinite,size.height.isFinite,
              size.width > 0,size.height > 0 else { return nil }
        return CGRect(origin:origin,size:size)
    }
    private static func protected(_ fields:[Any]) -> Bool {
        fields.isEmpty || (fields[1] as? String) == "AXSecureTextField" ||
            (fields[0] as? String) == "AXSecureTextField" || (fields[2] as? Bool == true)
    }
    private static let identity = ["AXRole","AXSubrole","AXProtectedContent"]
    private static func target(_ pid:pid_t) throws -> (FocusLease,AXUIElement?,AXUIElement?) {
        guard AXIsProcessTrusted() else { throw Failure.access }
        let app = AXUIElementCreateApplication(pid)
        let attrs = values(app,["AXFocusedWindow","AXFocusedUIElement"],forLease:true)
        guard !attrs.isEmpty else { throw Failure.stale }
        let window = element(attrs[0]), focus = element(attrs[1])
        if let focus {
            let fields = values(focus,identity,forLease:true)
            guard !fields.isEmpty, fields[0] is String else { throw Failure.stale }
            guard !protected(fields) else { throw Failure.sensitive }
        }
        var bounds:CGRect?
        if let window {
            let fields = values(window,["AXPosition","AXSize"],forLease:true)
            if !fields.isEmpty { bounds = frame(fields[0],fields[1]) }
        }
        return (FocusLease(pid:pid,window:window.map{Int(bitPattern:CFHash($0))} ?? 0,bounds:bounds,
                           focus:focus.map{Int(bitPattern:CFHash($0))} ?? 0),window,focus)
    }
    public static func lease(pid:pid_t) throws -> FocusLease { try target(pid).0 }

    /// Resolve the saved path against the same window and check the element's
    /// identity again. Never use old coordinates when an element disappears.
    public static func act(on node:WindowText.Node,in lease:FocusLease,press:Bool,typing:Bool,locationOnly:Bool = false) throws -> CGPoint? {
        try Task.checkCancellation()
        let (current,window,focus) = try target(lease.pid)
        guard current == lease,let id = node.localID, var item = node.path == "focus" ? focus : window ?? focus else {throw Failure.stale}
        for part in node.path.split(separator:".").dropFirst() {
            guard let index = Int(part),index > 0 else {throw Failure.stale}
            var child:CFArray?
            guard AXUIElementCopyAttributeValues(item,kAXChildrenAttribute as CFString,index-1,1,&child) == .success,
                  let list = child as? [AXUIElement],let fresh = list.first else {throw Failure.stale}
            item = fresh
        }
        let fields = values(item,identity+["AXEnabled","AXPosition","AXSize","AXTitle","AXDescription"])
        guard !protected(fields) else {throw Failure.sensitive}
        guard CFHash(item) == id,fields[0] as? String == node.role,fields[3] as? Bool != false,
              let box = frame(fields[4],fields[5]),!box.isEmpty else {throw Failure.stale}
        for raw in fields[6...7] {
            if let title = raw as? String,!clean(title).isEmpty,!node.label.contains(clean(title)) {throw Failure.stale}
        }
        if typing && !["AXTextField","AXTextArea","AXComboBox","AXSearchField"].contains(node.role) {throw Failure.sensitive}
        try Task.checkCancellation()
        guard try target(lease.pid).0 == current else {throw Failure.stale}
        if press && !locationOnly && box == node.bounds {
            switch AXUIElementPerformAction(item,kAXPressAction as CFString) {
            case .success: return nil
            case .actionUnsupported: break
            // A timeout can mean the target acted. Never send a second click.
            default:throw Failure.stale
            }
        }
        if box != node.bounds || press {
            // Unsupported AXPress can use the same verified hit path as a
            // control that moved. The caller checks this point again after
            // moving the independent cursor. A location check never presses.
            let point = CGPoint(x:box.midX,y:box.midY)
            guard lease.bounds?.contains(point) != false else {throw Failure.stale}
            var hit:AXUIElement?
            guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(),Float(point.x),Float(point.y),&hit) == .success,
                  let hit,CFEqual(item,hit) else {throw Failure.stale}
            return point
        }
        if locationOnly {throw Failure.stale}
        if focus == nil || !CFEqual(item,focus!) {
            guard AXUIElementSetAttributeValue(item,kAXFocusedAttribute as CFString,kCFBooleanTrue) == .success else {throw Failure.stale}
        }
        guard try target(lease.pid).0.focus == Int(bitPattern:id) else {throw Failure.stale}
        return nil
    }
    public static func matchesFocus(_ node:WindowText.Node,lease:FocusLease) throws -> Bool {
        let current = try target(lease.pid).0
        return current.sameWindow(as:lease) && node.localID == UInt(bitPattern:current.focus)
    }
    private static func editable(_ node:AXUIElement,role:String,enabled:Any) -> Bool {
        guard role == "AXTextArea" || role == "AXTextField",enabled as? Bool == true else {return false}
        for key in [kAXSelectedTextAttribute,kAXValueAttribute] {
            var writable:DarwinBoolean = false
            if AXUIElementIsAttributeSettable(node,key as CFString,&writable) == .success,writable.boolValue {return true}
        }
        return false
    }
    private static func readEditor(_ value:Any,selection:Any) -> WindowText.Editor? {
        guard let text = (value as? String) ?? (value as? NSAttributedString)?.string,
              CFGetTypeID(selection as CFTypeRef) == AXValueGetTypeID() else {return nil}
        let range = selection as! AXValue
        var span = CFRange(location:0,length:0)
        guard AXValueGetType(range) == .cfRange,AXValueGetValue(range,.cfRange,&span) else {return nil}
        return WindowText.Editor(value:text,selection:NSRange(location:span.location,length:span.length))
    }
    private static func selectionBounds(_ editor:WindowText.Editor,on node:AXUIElement) -> CGRect? {
        let range=editor.selection
        guard (1...256).contains(range.length),let selected=Range(range,in:editor.value),
              !editor.value[selected].contains(where:\.isNewline),!Task.isCancelled else {return nil}
        var span=CFRange(location:range.location,length:range.length)
        var result:CFTypeRef?
        var box=CGRect.zero
        guard let parameter=AXValueCreate(.cfRange,&span),
              AXUIElementCopyParameterizedAttributeValue(node,kAXBoundsForRangeParameterizedAttribute as CFString,
                                                         parameter,&result) == .success,
              let result,CFGetTypeID(result)==AXValueGetTypeID(),
              AXValueGetValue(result as! AXValue,.cgRect,&box),!box.isEmpty,
              !box.isInfinite,box.minX.isFinite,box.minY.isFinite,
              box.maxX.isFinite,box.maxY.isFinite else {return nil}
        return box
    }
    private static func selectionStyles(_ editor:WindowText.Editor,on node:AXUIElement,role:String) -> WindowText.Styles? {
        WindowText.Styles.proof(for:editor,role:role) { selection in
            var span = CFRange(location:selection.location,length:selection.length)
            var result:CFTypeRef?
            guard !Task.isCancelled,let parameter = AXValueCreate(.cfRange,&span),
                  AXUIElementCopyParameterizedAttributeValue(node,kAXAttributedStringForRangeParameterizedAttribute as CFString,
                                                            parameter,&result) == .success else {return nil}
            return result as? NSAttributedString
        }
    }
    public static func matchesEditor(_ editor:WindowText.Editor,lease:FocusLease) throws -> Bool {
        try Task.checkCancellation()
        let (current,_,focus) = try target(lease.pid)
        guard current == lease,let focus else {return false}
        let fields = values(focus,identity+["AXEnabled","AXFocused"])
        guard !protected(fields),let role = fields[0] as? String,fields[4] as? Bool == true,
              editable(focus,role:role,enabled:fields[3]) else {return false}
        let content = values(focus,["AXValue","AXSelectedTextRange"])
        guard !content.isEmpty,readEditor(content[0],selection:content[1]) == editor else {return false}
        if let expected = editor.styles {
            guard selectionStyles(editor,on:focus,role:role) == expected else {return false}
            // A range query addresses fixed offsets even if the selection moved.
            let latest = values(focus,["AXValue","AXSelectedTextRange"])
            guard !latest.isEmpty,readEditor(latest[0],selection:latest[1]) == editor else {return false}
        }
        try Task.checkCancellation()
        let (latest,_,stillFocused) = try target(lease.pid)
        return latest == lease && stillFocused.map{CFEqual(focus,$0)} == true
    }
    public static func snapshot(pid:pid_t) async throws -> WindowText {
        let worker = Task.detached(priority:.userInitiated) { try collect(pid) }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
    private static func clean(_ raw:String) -> String {
        let value = String(raw.prefix(240)).split(whereSeparator:\.isWhitespace).joined(separator:" ")
        if let url = URL(string:value), ["http","https"].contains(url.scheme),let host = url.host { return host }
        return value
    }
    private static func collect(_ pid:pid_t) throws -> WindowText {
        let (lease,window,focus) = try target(pid)
        guard let root = window ?? focus else { return WindowText(lease:lease,nodes:[],partial:true) }
        let defaultButton = values(root,["AXDefaultButton"]).first.flatMap(element)
        let deadline = ContinuousClock.now.advanced(by:.milliseconds(130))
        var work = [(root,"1",0)], seen = Set<UInt>(), rows:[WindowText.Node] = []
        var index = 0, partial = window == nil
        if let focus, !CFEqual(root,focus) { work.append((focus,"focus",1)) }
        while index < work.count && index < 340 && ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let (node,path,depth) = work[index]; index += 1
            guard seen.insert(CFHash(node)).inserted else { continue }
            let header = values(node,identity)
            guard !protected(header),let role = header[0] as? String else { partial = true; continue }
            let info = values(node,["AXTitle","AXDescription","AXEnabled","AXSelected","AXPosition","AXSize","AXIdentifier"])
            guard !info.isEmpty else { partial = true; continue }
            let focused = focus.map{CFEqual(node,$0)} ?? false
            var details:[String] = []
            func add(_ item:Any) {
                let rendered:String
                if let s = item as? String { rendered = clean(s) }
                else if let n = item as? NSNumber { rendered = n.stringValue }
                else if let date = item as? Date { rendered = date.ISO8601Format() }
                else { return }
                if !rendered.isEmpty && !details.contains(rendered) { details.append(rendered) }
            }
            add(info[0]); add(info[1])
            var editor:WindowText.Editor?
            if ["AXStaticText","AXCheckBox","AXSlider","AXRadioButton","AXPopUpButton","AXHeading","AXLink"].contains(role)
                || (focused && ["AXTextArea","AXTextField","AXComboBox"].contains(role)) {
                let captureEditor = focused && editable(node,role:role,enabled:info[2])
                let value = values(node,captureEditor ? ["AXValue","AXSelectedText","AXSelectedTextRange"] : ["AXValue","AXSelectedText"])
                if !value.isEmpty { add(value[0]); if focused { add(value[1]) } }
                if value.count == 3,let plain = readEditor(value[0],selection:value[2]) {
                    editor = plain
                    if let styles = selectionStyles(plain,on:node,role:role) {
                        editor = WindowText.Editor(value:plain.value,selection:plain.selection,styles:styles)
                    }
                }
            }
            var states:[String] = []
            if focused { states.append("focused") }
            if let defaultButton, CFEqual(defaultButton,node) { states.append("defaultAction") }
            if info[2] as? Bool == false { states.append("disabled") }
            if info[3] as? Bool == true { states.append("selected") }
            if role != "AXStaticText" && role != "AXGroup" {
                var actions:CFArray?
                if AXUIElementCopyActionNames(node,&actions) == .success, let names = actions as? [String] {
                    states += names.filter{["AXPress","AXShowMenu","AXScrollToVisible","AXIncrement","AXDecrement"].contains($0)}
                }
            }
            if !details.isEmpty || !states.isEmpty || !["AXGroup","AXStaticText","AXUnknown","AXLayoutArea"].contains(role) {
                rows.append(.init(path:path,role:role,label:details.joined(separator:" · "),state:states.joined(separator:","),bounds:frame(info[4],info[5]),localID:CFHash(node),editor:editor,
                                  selectionBounds:editor.flatMap{ selectionBounds($0,on:node) }))
            }
            guard depth < 16, work.count < 400, role != "AXStaticText" else { continue }
            var count:CFIndex = 0
            guard AXUIElementGetAttributeValueCount(node,kAXChildrenAttribute as CFString,&count) == .success,count > 0 else { continue }
            let take = min(400-work.count,96,count)
            if take < count { partial = true }
            var children:CFArray?
            if AXUIElementCopyAttributeValues(node,kAXChildrenAttribute as CFString,0,take,&children) == .success,
               let list = children as? [AXUIElement] {
                for (i,child) in list.enumerated() { work.append((child,path+"."+String(i+1),depth+1)) }
            }
        }
        return WindowText(lease:lease,nodes:rows,partial:partial || index < work.count)
    }
}
