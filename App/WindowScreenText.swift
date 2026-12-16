import AssistantCore
import AssistantScreenText
import Foundation

/// The thin-tree decision and pane grouping adapt OpenSkydive src/screentext.js
/// (MIT, 9c7f01324526). See tools/WindowMCP/OpenSkydive-LICENSE.
/// Run Vision on the already captured window only. OCR is evidence to read,
/// never a target, keyboard shortcut, menu ID, or permission to issue input.
enum WindowScreenText {
    static func sparse(_ rows:String)->Bool {
        let lines=rows.split(separator:"\n")
        return lines.isEmpty || (lines.count<=4 && lines.allSatisfy {
            $0.contains("] AXButton ") || $0.contains("] AXScrollBar ")
        })
    }

    /// Find at most one sidebar. A gap between two chat bubbles cannot split
    /// the conversation unless every line in the window leaves that gap open.
    static func panes(_ lines:[VisibleText.Line],size:CGSize)->[[VisibleText.Line]] {
        guard !lines.isEmpty,size.width>0,size.height>0 else {return []}
        var spans=lines.sorted{$0.rect.minX<$1.rect.minX}
        var right = -CGFloat.infinity
        var split:Int?
        for (i,item) in spans.enumerated() {
            if i>=3, right<=0.45,(item.rect.minX-right)*size.width>=24 {split=i;break}
            right=max(right,item.rect.maxX)
        }
        func earlier(_ l:VisibleText.Line,_ r:VisibleText.Line)->Bool {
            let a=(l.rect.midY*size.height/12).rounded(),b=(r.rect.midY*size.height/12).rounded()
            if a != b {return a<b}
            return l.rect.midX<r.rect.midX
        }
        if let split {
            return [spans.prefix(split).sorted(by:earlier),spans.dropFirst(split).sorted(by:earlier)]
        }
        spans.sort(by:earlier)
        return [spans]
    }

    static func format(_ recognized:VisibleText,size:CGSize) throws ->String {
        let lines=recognized.lines
        for line in lines where WindowWorkspacePolicy.privateText(line.text) {
            throw WindowWorkspace.Failure.blocked
        }
        var results=[String](),cost=0
        let columns=panes(lines,size:size)
        for (n,column) in columns.enumerated() {
            for line in column {
                let text=line.text.split(whereSeparator:\.isWhitespace).joined(separator:" ")
                guard !text.isEmpty,!WindowWorkspacePolicy.privateField(text),
                      LogRedactor.clean(text)==text else {continue}
                let prefix=columns.count>1 ? "OCR pane \(n+1) ":"OCR "
                let safe=String(text.prefix(190)).replacingOccurrences(of:"[#",with:"［#")
                let row=prefix+String(reflecting:safe)+" (read)"
                guard cost+row.utf8.count+1<=3000 else {return results.joined(separator:"\n")}
                results.append(row)
                cost+=row.utf8.count+1
            }
        }
        return results.joined(separator:"\n")
    }

    static func enrich(_ rows:String,image:Data,size:CGSize,
                       scan:@Sendable (Data) async throws -> VisibleText = {try await VisibleText.scan($0)}) async throws ->String {
        guard sparse(rows) else {return rows}
        try Task.checkCancellation()
        let words:VisibleText?
        do {words=try await scan(image)}
        catch is CancellationError {throw CancellationError()}
        catch {words=nil}
        try Task.checkCancellation()
        let extra=try words.map {try format($0,size:size)} ?? ""
        if rows.isEmpty && extra.isEmpty {return "No readable controls or text in this window."}
        return [rows,extra].filter{!$0.isEmpty}.joined(separator:"\n")
    }
}
