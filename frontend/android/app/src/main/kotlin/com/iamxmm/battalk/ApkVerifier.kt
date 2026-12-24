// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package com.iamxmm.battalk

import android.content.Context
import android.content.pm.ApplicationInfo
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.content.pm.Signature
import android.os.Build

/** 应用内升级在打开系统安装器之前，核对安装包与本机应用是不是同一个应用。 */
object ApkVerifier {
    @Suppress("DEPRECATION")
    private val signatureFlags: Int =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            // Android 9 读安装包时只给 GET_SIGNING_CERTIFICATES 会取不到证书，两个都带上
            PackageManager.GET_SIGNING_CERTIFICATES or PackageManager.GET_SIGNATURES
        } else {
            PackageManager.GET_SIGNATURES
        }

    /** 包名相同、签名证书完全相同，且不是可调试的包。读不出来一律返回 false。 */
    fun matchesInstalledApp(context: Context, path: String): Boolean {
        return try {
            val manager = context.packageManager
            val archive = manager.getPackageArchiveInfo(path, signatureFlags) ?: return false
            val own = manager.getPackageInfo(context.packageName, signatureFlags)
            accepts(
                samePackage = archive.packageName == context.packageName,
                ownSigners = signersOf(own),
                signers = signersOf(archive),
                flags = archive.applicationInfo?.flags,
            )
        } catch (_: Exception) {
            false
        }
    }

    /** 可调试的包能被电脑读出全部数据，签名对也不装。[flags] 为 null 表示读不出来。 */
    internal fun accepts(
        samePackage: Boolean,
        ownSigners: Set<Any>,
        signers: Set<Any>,
        flags: Int?,
    ): Boolean = samePackage &&
        ownSigners.isNotEmpty() && ownSigners == signers &&
        flags != null && flags and ApplicationInfo.FLAG_DEBUGGABLE == 0

    @Suppress("DEPRECATION")
    private fun signersOf(info: PackageInfo): Set<Signature> {
        val signers = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info.signingInfo?.apkContentsSigners ?: info.signatures
        } else {
            info.signatures
        }
        return signers?.toSet() ?: emptySet()
    }
}
