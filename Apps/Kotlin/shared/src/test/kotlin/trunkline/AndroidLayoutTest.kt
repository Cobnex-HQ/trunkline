package trunkline

import kotlin.test.*

class AndroidLayoutTest {
    @Test fun compactUsesBottomNavigation() {
        assertFalse(AndroidLayout(599,800).rail)
        assertFalse(AndroidLayout(399,800).split)
    }
    @Test fun mediumUsesRailWithSinglePane() {
        assertTrue(AndroidLayout(600,900).rail)
        assertFalse(AndroidLayout(839,900).split)
    }
    @Test fun expandedUsesTwoPanesAndShortLandscapeKeepsContentAccessible() {
        assertTrue(AndroidLayout(840,900).split)
        assertTrue(AndroidLayout(1100,700).rail)
        assertTrue(AndroidLayout(860,355).short)
        assertFalse(AndroidLayout(860,355).split)
    }
}
