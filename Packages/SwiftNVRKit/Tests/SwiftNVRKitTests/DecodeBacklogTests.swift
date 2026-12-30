import Testing
@testable import SwiftNVRKit

@Suite("Decode backlog")
struct DecodeBacklogTests {
    @Test("after falling behind, nothing is admitted until the next keyframe")
    func skipsToKeyframe() {
        var backlog = DecodeBacklog(limit: 2)
        func admit(picture: Bool = true, keyframe: Bool = false) -> Bool {
            backlog.admit(hasPicture: picture, isKeyframe: keyframe)
        }
        var results = [admit(keyframe: true), admit(), admit()]
        #expect(results == [true, true, false])
        backlog.finish()
        results = [admit(), admit(picture: false)]
        #expect(results == [false, true])
        backlog.finish()
        let keyframe = admit(keyframe: true)
        #expect(keyframe)
        backlog.finish()
        let next = admit()
        #expect(next)
    }
}
