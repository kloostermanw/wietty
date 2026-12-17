import Foundation
import Testing
import WiettyCore

struct BuildIdentityTests {
    @Test func bothImagesAreFound() {
        let parts = BuildIdentity.current.split(separator: "+")
        #expect(parts.count == 2)
        for part in parts { #expect(UUID(uuidString: String(part)) != nil) }
    }

    @Test func itIsStable() {
        #expect(BuildIdentity.current == BuildIdentity.current)
    }

    @Test func anImageThatIsNotLoadedIsUnknown() {
        #expect(BuildIdentity.uuid(ofImage: "NoSuchImage") == nil)
        #expect(BuildIdentity.joined([nil, nil]) == "unknown+unknown")
    }

    @Test func theProcessesOwnIdentityIsKnown() {
        #expect(BuildIdentity.isKnown(BuildIdentity.current))
    }

    @Test(arguments: ["unknown+unknown", "A+unknown", "unknown+B", "A", "A+B+C", "+B", ""])
    func anIdentityThatMissesAnImageIsNotKnown(_ identity: String) {
        #expect(!BuildIdentity.isKnown(identity))
    }
}
