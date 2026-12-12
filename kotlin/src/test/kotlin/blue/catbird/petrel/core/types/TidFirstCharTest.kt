package blue.catbird.petrel.core.types

import kotlin.test.Test
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class TidFirstCharTest {
    @Test
    fun firstCharMustKeepTopBitClear() {
        for (c in "234567ab") assertTrue(TID.isValid(c + "222222222222"), "first char $c")
        for (c in "cdefghijklmnopqrstuvwxyz") assertFalse(TID.isValid(c + "222222222222"), "first char $c")
    }
}
