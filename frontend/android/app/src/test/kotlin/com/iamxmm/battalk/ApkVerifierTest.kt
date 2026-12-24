// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package com.iamxmm.battalk

import android.content.pm.ApplicationInfo
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ApkVerifierTest {
    private fun accepts(
        samePackage: Boolean = true,
        own: Set<Any> = setOf("a"),
        signers: Set<Any> = setOf("a"),
        flags: Int? = ApplicationInfo.FLAG_HAS_CODE,
    ) = ApkVerifier.accepts(samePackage, own, signers, flags)

    @Test
    fun acceptsSameAppReleaseBuild() = assertTrue(accepts())

    @Test
    fun rejectsDebuggableOrUnreadableFlags() {
        assertFalse(accepts(flags = ApplicationInfo.FLAG_HAS_CODE or ApplicationInfo.FLAG_DEBUGGABLE))
        assertFalse(accepts(flags = null))
    }

    @Test
    fun rejectsOtherPackageOrSigners() {
        assertFalse(accepts(samePackage = false))
        assertFalse(accepts(signers = setOf("b")))
        assertFalse(accepts(signers = setOf("a", "b")))
        assertFalse(accepts(own = emptySet(), signers = emptySet()))
    }
}
