package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PortedInstrumentProfilesTest {
    @Test
    fun zeehoAliasesKeepTheirOwnProfilesAndRejectNinebotName() {
        val ae6 = InstrumentModel.ZEEHO_AE6
        val qianjiang = InstrumentModel.QJ_SAISA_450

        assertTrue(requireNotNull(ae6.profile).acceptsMediaSize(2048, 968))
        assertEquals(StreamProfile.Transport.ZEEHO_SE_PLUS_TCP, qianjiang.profile?.transport())
        assertFalse(ae6.matches("DIRECT-9c4hIpQe5"))
        assertFalse(qianjiang.matches("DIRECT-9c4hIpQe5"))
    }

    @Test
    fun reusedTransportsCarryTheNewDashboardsNativeGeometry() {
        for ((model, size) in listOf(
            InstrumentModel.KOVE_450_RALLY to (1280 to 640),
            InstrumentModel.KOVE_800X to (600 to 1024),
            InstrumentModel.BENELLI_552X_2024 to (800 to 480),
        )) {
            val profile = requireNotNull(model.profile)
            assertEquals(size, profile.width() to profile.height())
        }
        assertTrue(InstrumentModel.KOVE_450_RALLY.usesThinkerRide)
        assertTrue(InstrumentModel.KOVE_800X.usesThinkerRide)
        assertEquals(StreamProfile.Transport.EASYCONN_TCP, InstrumentModel.BENELLI_552X_2024.profile?.transport())
    }
}
