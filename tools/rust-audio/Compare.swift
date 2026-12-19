import Foundation

import CloudyPCM

// No device, utterance, or recognizer involved. Both versions operate on
// the same edge cases, with equal preallocated space and PCM precision.
@inline(never) func swiftPCM(_ src:UnsafePointer<Float>,_ dst:UnsafeMutablePointer<Int16>,_ n:Int)->Double {
    var power=0.0
    for i in 0..<n {
        let value=src[i].isFinite ? max(-1,min(1,src[i])) : 0
        dst[i]=Int16(value * 32767).littleEndian
        power+=Double(value*value)
    }
    return power
}
let size=1024
var x=(0..<size).map{ Float(($0*49)%301-150)/140 }
x[0] = .nan
x[1] = .infinity
x[2] = -.infinity
let a=UnsafeMutablePointer<Int16>.allocate(capacity:size)
let b=UnsafeMutablePointer<Int16>.allocate(capacity:size)
defer {a.deallocate();b.deallocate()}
x.withUnsafeBufferPointer { input in
    let p=input.baseAddress!
    let n=20000
    for k in [0,1,3,127,256,512,1024] {
        precondition(swiftPCM(p,a,k)==cloudy_pcm(p,b,k))
        for j in 0..<k {precondition(a[j]==b[j])}
    }
    var sum=0.0
    func timed(_ native:Bool)->Double {
        let start=DispatchTime.now().uptimeNanoseconds
        for i in 0..<n {
            sum+=native ? cloudy_pcm(p,b,size) : swiftPCM(p,a,size)
            sum+=Double((native ? b:a)[i%size])
        }
        return Double(DispatchTime.now().uptimeNanoseconds-start)/Double(n)
    }
    var s=[Double](),r=[Double]()
    for j in 0..<11 {
        if j%2==0 {s.append(timed(false));r.append(timed(true))}
        else {r.append(timed(true));s.append(timed(false))}
    }
    print("Matched PCM and energy. Median ns per 1024 frames. Swift",s.sorted()[5],"Rust",r.sorted()[5],"sum",sum)
}
