import CoreGraphics
import Testing
@testable import FreefallCore

@Suite struct TileTests {
    @Test func tilePositionsComputeExactVisibleFrames() {
        let screen = CGRect(x: 0, y: 25, width: 1440, height: 875)
        #expect(TilePosition.left.frame(in: screen) == CGRect(x: 0, y: 25, width: 720, height: 875))
        #expect(TilePosition.right.frame(in: screen) == CGRect(x: 720, y: 25, width: 720, height: 875))
        #expect(TilePosition.top.frame(in: screen) == CGRect(x: 0, y: 25, width: 1440, height: 437.5))
        #expect(TilePosition.bottom.frame(in: screen) == CGRect(x: 0, y: 462.5, width: 1440, height: 437.5))
        #expect(TilePosition.max.frame(in: screen) == screen)
        #expect(TilePosition.center.frame(in: screen) == CGRect(x: 180, y: 113, width: 1080, height: 700))
    }

    @Test func parserHandlesTileSyntaxAliasesAndSafety() {
        let left = CommandParser.parse("tile left")?.command
        #expect(left == .tile(target: nil, position: .left))
        #expect(left?.verb == "tile")
        #expect(left?.isMutating == true)
        #expect(left?.isGuideSafe == false)

        let named = CommandParser.parse("tile \"Calculator\" right")?.command
        #expect(named == .tile(target: "Calculator", position: .right))

        let alias = CommandParser.parse("tile \"Notes\" maximize")?.command
        #expect(alias == .tile(target: "Notes", position: .max))

        let full = CommandParser.parse("tile full")?.command
        #expect(full == .tile(target: nil, position: .max))

        if case .rejected = CommandParser.parse("tile diagonal")?.result {} else {
            Issue.record("expected rejection for invalid tile position")
        }
        #expect(CommandParser.parse("Tile the floor nicely") == nil)
    }
}
