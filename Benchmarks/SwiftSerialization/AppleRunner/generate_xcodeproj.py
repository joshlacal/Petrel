#!/usr/bin/env python3
"""Generate AppleRunner.xcodeproj with:
  1. PetrelNewCodableEngine.framework (iOS 27.0 / macOS 27.0, dynamic)
  2. SerializationBenchApp (iOS 18.0 app, embeds framework, NEVER links it — dlopen behind #available(iOS 27, *))
  3. SerializationBenchMacHost (macOS 15.0 CLI, depends on framework, NEVER links it — dlopen behind #available(macOS 27, *))
"""

import hashlib
import os

ROOT = os.path.dirname(os.path.abspath(__file__))
PROJ_DIR = os.path.join(ROOT, "AppleRunner.xcodeproj")
SCHEMES_DIR = os.path.join(PROJ_DIR, "xcshareddata", "xcschemes")
os.makedirs(SCHEMES_DIR, exist_ok=True)


def uid(name: str) -> str:
    return hashlib.md5(f"PetrelAppleRunner::{name}".encode()).hexdigest()[:24].upper()


FIXTURES = [
    "MANIFEST.json",
    "feed-discover-real.json",
    "profile-real.json",
    "timeline-real-type-first.json",
    "timeline-real.json",
    "timeline-synthetic-50.json",
    "timeline-valid-50.json",
    "timeline-valid-50.min.json",
]

# File references
F_ENGINE_SHIM = uid("file:Engine/EngineShim.swift")
F_ENGINE_PLIST = uid("file:Engine/Info.plist")
F_BACKEND = uid("file:Shared/SerializationBackend.swift")
F_RUNNER = uid("file:Shared/BenchmarkRunner.swift")
F_MALLOC_H = uid("file:Shared/DarwinMallocCountHost.h")
F_MALLOC_C = uid("file:Shared/DarwinMallocCountHost.c")
F_IOS_APP = uid("file:iOSApp/BenchApp.swift")
F_IOS_PLIST = uid("file:iOSApp/Info.plist")
F_MAC_MAIN = uid("file:macOSHost/main.swift")
F_FIXTURES = {name: uid(f"file:Fixture:{name}") for name in FIXTURES}

# Product file references
P_ENGINE = uid("prod:PetrelNewCodableEngine.framework")
P_IOS_APP = uid("prod:SerializationBenchApp.app")
P_MAC_HOST = uid("prod:SerializationBenchMacHost")

# Build files
BF_ENGINE_SHIM = uid("bf:engine:EngineShim")
BF_ENGINE_PKG = uid("bf:engine:NewCodableEngine")

BF_IOS_APP = uid("bf:ios:BenchApp")
BF_IOS_BACKEND = uid("bf:ios:Backend")
BF_IOS_RUNNER = uid("bf:ios:Runner")
BF_IOS_MALLOC_C = uid("bf:ios:MallocC")
BF_IOS_PETREL = uid("bf:ios:Petrel")
BF_IOS_EMBED_ENGINE = uid("bf:ios:EmbedEngine")
BF_IOS_FIXTURES = {name: uid(f"bf:ios:Fixture:{name}") for name in FIXTURES}

BF_MAC_MAIN = uid("bf:mac:main")
BF_MAC_BACKEND = uid("bf:mac:Backend")
BF_MAC_RUNNER = uid("bf:mac:Runner")
BF_MAC_MALLOC_C = uid("bf:mac:MallocC")
BF_MAC_PETREL = uid("bf:mac:Petrel")

# SwiftPM local package references & product dependencies
PKG_PETREL = uid("pkg:Petrel")
PKG_BENCH = uid("pkg:PetrelSerializationBench")

SPD_ENGINE_NEWCODABLE = uid("spd:engine:NewCodableEngine")
SPD_IOS_PETREL = uid("spd:ios:Petrel")
SPD_MAC_PETREL = uid("spd:mac:Petrel")

# Targets
T_ENGINE = uid("target:PetrelNewCodableEngine")
T_IOS = uid("target:SerializationBenchApp")
T_MAC = uid("target:SerializationBenchMacHost")

# Target dependencies & proxies
PROXY_ENGINE_FOR_IOS = uid("proxy:engine:ios")
DEP_ENGINE_FOR_IOS = uid("dep:engine:ios")
PROXY_ENGINE_FOR_MAC = uid("proxy:engine:mac")
DEP_ENGINE_FOR_MAC = uid("dep:engine:mac")

# Build phases
PH_ENGINE_SRC = uid("ph:engine:src")
PH_ENGINE_FW = uid("ph:engine:fw")
PH_ENGINE_RES = uid("ph:engine:res")

PH_IOS_SRC = uid("ph:ios:src")
PH_IOS_FW = uid("ph:ios:fw")
PH_IOS_RES = uid("ph:ios:res")
PH_IOS_EMBED = uid("ph:ios:embed")

PH_MAC_SRC = uid("ph:mac:src")
PH_MAC_FW = uid("ph:mac:fw")

# Groups
G_ROOT = uid("grp:root")
G_ENGINE = uid("grp:Engine")
G_SHARED = uid("grp:Shared")
G_IOS = uid("grp:iOSApp")
G_MAC = uid("grp:macOSHost")
G_FIXTURES = uid("grp:Fixtures")
G_PRODUCTS = uid("grp:Products")

# Project & Build configs
PROJECT_ID = uid("project:AppleRunner")
CL_PROJECT = uid("cl:project")
CFG_PROJECT_DEBUG = uid("cfg:project:Debug")
CFG_PROJECT_RELEASE = uid("cfg:project:Release")

CL_ENGINE = uid("cl:engine")
CFG_ENGINE_DEBUG = uid("cfg:engine:Debug")
CFG_ENGINE_RELEASE = uid("cfg:engine:Release")

CL_IOS = uid("cl:ios")
CFG_IOS_DEBUG = uid("cfg:ios:Debug")
CFG_IOS_RELEASE = uid("cfg:ios:Release")

CL_MAC = uid("cl:mac")
CFG_MAC_DEBUG = uid("cfg:mac:Debug")
CFG_MAC_RELEASE = uid("cfg:mac:Release")

TEAM_ID = "44U2ZPNQPK"

fixture_file_refs = "\n".join(
    f'\t\t{F_FIXTURES[n]} /* {n} */ = {{isa = PBXFileReference; lastKnownFileType = text.json; name = "{n}"; path = "../Sources/SerializationBench/Fixtures/{n}"; sourceTree = "<group>"; }};'
    for n in FIXTURES
)
fixture_ios_bfs = "\n".join(
    f'\t\t{BF_IOS_FIXTURES[n]} /* {n} in Resources */ = {{isa = PBXBuildFile; fileRef = {F_FIXTURES[n]} /* {n} */; }};'
    for n in FIXTURES
)
fixture_ios_res_list = "\n".join(
    f'\t\t\t\t{BF_IOS_FIXTURES[n]} /* {n} in Resources */,'
    for n in FIXTURES
)
fixture_group_list = "\n".join(
    f'\t\t\t\t{F_FIXTURES[n]} /* {n} */,'
    for n in FIXTURES
)

pbxproj = f"""// !$*UTF8*$!
{{
	archiveVersion = 1;
	classes = {{
	}};
	objectVersion = 56;
	objects = {{

/* Begin PBXBuildFile section */
		{BF_ENGINE_SHIM} /* EngineShim.swift in Sources */ = {{isa = PBXBuildFile; fileRef = {F_ENGINE_SHIM} /* EngineShim.swift */; }};
		{BF_ENGINE_PKG} /* NewCodableEngine in Frameworks */ = {{isa = PBXBuildFile; productRef = {SPD_ENGINE_NEWCODABLE} /* NewCodableEngine */; }};
		{BF_IOS_APP} /* BenchApp.swift in Sources */ = {{isa = PBXBuildFile; fileRef = {F_IOS_APP} /* BenchApp.swift */; }};
		{BF_IOS_BACKEND} /* SerializationBackend.swift in Sources */ = {{isa = PBXBuildFile; fileRef = {F_BACKEND} /* SerializationBackend.swift */; }};
		{BF_IOS_RUNNER} /* BenchmarkRunner.swift in Sources */ = {{isa = PBXBuildFile; fileRef = {F_RUNNER} /* BenchmarkRunner.swift */; }};
		{BF_IOS_MALLOC_C} /* DarwinMallocCountHost.c in Sources */ = {{isa = PBXBuildFile; fileRef = {F_MALLOC_C} /* DarwinMallocCountHost.c */; }};
		{BF_IOS_PETREL} /* Petrel in Frameworks */ = {{isa = PBXBuildFile; productRef = {SPD_IOS_PETREL} /* Petrel */; }};
		{BF_IOS_EMBED_ENGINE} /* PetrelNewCodableEngine.framework in Embed Frameworks */ = {{isa = PBXBuildFile; fileRef = {P_ENGINE} /* PetrelNewCodableEngine.framework */; settings = {{ATTRIBUTES = (CodeSignOnCopy, RemoveHeadersOnCopy, ); }}; }};
{fixture_ios_bfs}
		{BF_MAC_MAIN} /* main.swift in Sources */ = {{isa = PBXBuildFile; fileRef = {F_MAC_MAIN} /* main.swift */; }};
		{BF_MAC_BACKEND} /* SerializationBackend.swift in Sources */ = {{isa = PBXBuildFile; fileRef = {F_BACKEND} /* SerializationBackend.swift */; }};
		{BF_MAC_RUNNER} /* BenchmarkRunner.swift in Sources */ = {{isa = PBXBuildFile; fileRef = {F_RUNNER} /* BenchmarkRunner.swift */; }};
		{BF_MAC_MALLOC_C} /* DarwinMallocCountHost.c in Sources */ = {{isa = PBXBuildFile; fileRef = {F_MALLOC_C} /* DarwinMallocCountHost.c */; }};
		{BF_MAC_PETREL} /* Petrel in Frameworks */ = {{isa = PBXBuildFile; productRef = {SPD_MAC_PETREL} /* Petrel */; }};
/* End PBXBuildFile section */

/* Begin PBXContainerItemProxy section */
		{PROXY_ENGINE_FOR_IOS} /* PBXContainerItemProxy */ = {{
			isa = PBXContainerItemProxy;
			containerPortal = {PROJECT_ID} /* Project object */;
			proxyType = 1;
			remoteGlobalIDString = {T_ENGINE};
			remoteInfo = PetrelNewCodableEngine;
		}};
		{PROXY_ENGINE_FOR_MAC} /* PBXContainerItemProxy */ = {{
			isa = PBXContainerItemProxy;
			containerPortal = {PROJECT_ID} /* Project object */;
			proxyType = 1;
			remoteGlobalIDString = {T_ENGINE};
			remoteInfo = PetrelNewCodableEngine;
		}};
/* End PBXContainerItemProxy section */

/* Begin PBXCopyFilesBuildPhase section */
		{PH_IOS_EMBED} /* Embed Frameworks */ = {{
			isa = PBXCopyFilesBuildPhase;
			buildActionMask = 2147483647;
			dstPath = "";
			dstSubfolderSpec = 10;
			files = (
				{BF_IOS_EMBED_ENGINE} /* PetrelNewCodableEngine.framework in Embed Frameworks */,
			);
			name = "Embed Frameworks";
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXCopyFilesBuildPhase section */

/* Begin PBXFileReference section */
		{F_ENGINE_SHIM} /* EngineShim.swift */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = EngineShim.swift; sourceTree = "<group>"; }};
		{F_ENGINE_PLIST} /* Info.plist */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = Info.plist; sourceTree = "<group>"; }};
		{F_BACKEND} /* SerializationBackend.swift */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = SerializationBackend.swift; sourceTree = "<group>"; }};
		{F_RUNNER} /* BenchmarkRunner.swift */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = BenchmarkRunner.swift; sourceTree = "<group>"; }};
		{F_MALLOC_H} /* DarwinMallocCountHost.h */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.c.h; path = DarwinMallocCountHost.h; sourceTree = "<group>"; }};
		{F_MALLOC_C} /* DarwinMallocCountHost.c */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.c.c; path = DarwinMallocCountHost.c; sourceTree = "<group>"; }};
		{F_IOS_APP} /* BenchApp.swift */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = BenchApp.swift; sourceTree = "<group>"; }};
		{F_IOS_PLIST} /* Info.plist */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = Info.plist; sourceTree = "<group>"; }};
		{F_MAC_MAIN} /* main.swift */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = main.swift; sourceTree = "<group>"; }};
{fixture_file_refs}
		{P_ENGINE} /* PetrelNewCodableEngine.framework */ = {{isa = PBXFileReference; explicitFileType = wrapper.framework; includeInIndex = 0; path = PetrelNewCodableEngine.framework; sourceTree = BUILT_PRODUCTS_DIR; }};
		{P_IOS_APP} /* SerializationBenchApp.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = SerializationBenchApp.app; sourceTree = BUILT_PRODUCTS_DIR; }};
		{P_MAC_HOST} /* SerializationBenchMacHost */ = {{isa = PBXFileReference; explicitFileType = "compiled.mach-o.executable"; includeInIndex = 0; path = SerializationBenchMacHost; sourceTree = BUILT_PRODUCTS_DIR; }};
/* End PBXFileReference section */

/* Begin PBXFrameworksBuildPhase section */
		{PH_ENGINE_FW} /* Frameworks */ = {{
			isa = PBXFrameworksBuildPhase;
			buildActionMask = 2147483647;
			files = (
				{BF_ENGINE_PKG} /* NewCodableEngine in Frameworks */,
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
		{PH_IOS_FW} /* Frameworks */ = {{
			isa = PBXFrameworksBuildPhase;
			buildActionMask = 2147483647;
			files = (
				{BF_IOS_PETREL} /* Petrel in Frameworks */,
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
		{PH_MAC_FW} /* Frameworks */ = {{
			isa = PBXFrameworksBuildPhase;
			buildActionMask = 2147483647;
			files = (
				{BF_MAC_PETREL} /* Petrel in Frameworks */,
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXFrameworksBuildPhase section */

/* Begin PBXGroup section */
		{G_ROOT} = {{
			isa = PBXGroup;
			children = (
				{G_ENGINE} /* Engine */,
				{G_SHARED} /* Shared */,
				{G_IOS} /* iOSApp */,
				{G_MAC} /* macOSHost */,
				{G_FIXTURES} /* Fixtures */,
				{G_PRODUCTS} /* Products */,
			);
			sourceTree = "<group>";
		}};
		{G_ENGINE} /* Engine */ = {{
			isa = PBXGroup;
			children = (
				{F_ENGINE_SHIM} /* EngineShim.swift */,
				{F_ENGINE_PLIST} /* Info.plist */,
			);
			path = Engine;
			sourceTree = "<group>";
		}};
		{G_SHARED} /* Shared */ = {{
			isa = PBXGroup;
			children = (
				{F_BACKEND} /* SerializationBackend.swift */,
				{F_RUNNER} /* BenchmarkRunner.swift */,
				{F_MALLOC_H} /* DarwinMallocCountHost.h */,
				{F_MALLOC_C} /* DarwinMallocCountHost.c */,
			);
			path = Shared;
			sourceTree = "<group>";
		}};
		{G_IOS} /* iOSApp */ = {{
			isa = PBXGroup;
			children = (
				{F_IOS_APP} /* BenchApp.swift */,
				{F_IOS_PLIST} /* Info.plist */,
			);
			path = iOSApp;
			sourceTree = "<group>";
		}};
		{G_MAC} /* macOSHost */ = {{
			isa = PBXGroup;
			children = (
				{F_MAC_MAIN} /* main.swift */,
			);
			path = macOSHost;
			sourceTree = "<group>";
		}};
		{G_FIXTURES} /* Fixtures */ = {{
			isa = PBXGroup;
			children = (
{fixture_group_list}
			);
			name = Fixtures;
			sourceTree = "<group>";
		}};
		{G_PRODUCTS} /* Products */ = {{
			isa = PBXGroup;
			children = (
				{P_ENGINE} /* PetrelNewCodableEngine.framework */,
				{P_IOS_APP} /* SerializationBenchApp.app */,
				{P_MAC_HOST} /* SerializationBenchMacHost */,
			);
			name = Products;
			sourceTree = "<group>";
		}};
/* End PBXGroup section */

/* Begin PBXNativeTarget section */
		{T_ENGINE} /* PetrelNewCodableEngine */ = {{
			isa = PBXNativeTarget;
			buildConfigurationList = {CL_ENGINE} /* Build configuration list for PBXNativeTarget "PetrelNewCodableEngine" */;
			buildPhases = (
				{PH_ENGINE_SRC} /* Sources */,
				{PH_ENGINE_FW} /* Frameworks */,
				{PH_ENGINE_RES} /* Resources */,
			);
			buildRules = (
			);
			dependencies = (
			);
			name = PetrelNewCodableEngine;
			packageProductDependencies = (
				{SPD_ENGINE_NEWCODABLE} /* NewCodableEngine */,
			);
			productName = PetrelNewCodableEngine;
			productReference = {P_ENGINE} /* PetrelNewCodableEngine.framework */;
			productType = "com.apple.product-type.framework";
		}};
		{T_IOS} /* SerializationBenchApp */ = {{
			isa = PBXNativeTarget;
			buildConfigurationList = {CL_IOS} /* Build configuration list for PBXNativeTarget "SerializationBenchApp" */;
			buildPhases = (
				{PH_IOS_SRC} /* Sources */,
				{PH_IOS_FW} /* Frameworks */,
				{PH_IOS_RES} /* Resources */,
				{PH_IOS_EMBED} /* Embed Frameworks */,
			);
			buildRules = (
			);
			dependencies = (
				{DEP_ENGINE_FOR_IOS} /* PBXTargetDependency */,
			);
			name = SerializationBenchApp;
			packageProductDependencies = (
				{SPD_IOS_PETREL} /* Petrel */,
			);
			productName = SerializationBenchApp;
			productReference = {P_IOS_APP} /* SerializationBenchApp.app */;
			productType = "com.apple.product-type.application";
		}};
		{T_MAC} /* SerializationBenchMacHost */ = {{
			isa = PBXNativeTarget;
			buildConfigurationList = {CL_MAC} /* Build configuration list for PBXNativeTarget "SerializationBenchMacHost" */;
			buildPhases = (
				{PH_MAC_SRC} /* Sources */,
				{PH_MAC_FW} /* Frameworks */,
			);
			buildRules = (
			);
			dependencies = (
				{DEP_ENGINE_FOR_MAC} /* PBXTargetDependency */,
			);
			name = SerializationBenchMacHost;
			packageProductDependencies = (
				{SPD_MAC_PETREL} /* Petrel */,
			);
			productName = SerializationBenchMacHost;
			productReference = {P_MAC_HOST} /* SerializationBenchMacHost */;
			productType = "com.apple.product-type.tool";
		}};
/* End PBXNativeTarget section */

/* Begin PBXProject section */
		{PROJECT_ID} /* Project object */ = {{
			isa = PBXProject;
			attributes = {{
				BuildIndependentTargetsInParallel = 1;
				LastSwiftUpdateCheck = 2700;
				LastUpgradeCheck = 2700;
			}};
			buildConfigurationList = {CL_PROJECT} /* Build configuration list for PBXProject "AppleRunner" */;
			compatibilityVersion = "Xcode 15.0";
			developmentRegion = en;
			hasScannedForEncodings = 0;
			knownRegions = (
				en,
			);
			mainGroup = {G_ROOT};
			packageReferences = (
				{PKG_PETREL} /* XCLocalSwiftPackageReference "../../.." */,
				{PKG_BENCH} /* XCLocalSwiftPackageReference ".." */,
			);
			productRefGroup = {G_PRODUCTS} /* Products */;
			projectDirPath = "";
			projectRoot = "";
			targets = (
				{T_ENGINE} /* PetrelNewCodableEngine */,
				{T_IOS} /* SerializationBenchApp */,
				{T_MAC} /* SerializationBenchMacHost */,
			);
		}};
/* End PBXProject section */

/* Begin PBXResourcesBuildPhase section */
		{PH_ENGINE_RES} /* Resources */ = {{
			isa = PBXResourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
		{PH_IOS_RES} /* Resources */ = {{
			isa = PBXResourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
{fixture_ios_res_list}
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXResourcesBuildPhase section */

/* Begin PBXSourcesBuildPhase section */
		{PH_ENGINE_SRC} /* Sources */ = {{
			isa = PBXSourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
				{BF_ENGINE_SHIM} /* EngineShim.swift in Sources */,
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
		{PH_IOS_SRC} /* Sources */ = {{
			isa = PBXSourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
				{BF_IOS_APP} /* BenchApp.swift in Sources */,
				{BF_IOS_BACKEND} /* SerializationBackend.swift in Sources */,
				{BF_IOS_RUNNER} /* BenchmarkRunner.swift in Sources */,
				{BF_IOS_MALLOC_C} /* DarwinMallocCountHost.c in Sources */,
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
		{PH_MAC_SRC} /* Sources */ = {{
			isa = PBXSourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
				{BF_MAC_MAIN} /* main.swift in Sources */,
				{BF_MAC_BACKEND} /* SerializationBackend.swift in Sources */,
				{BF_MAC_RUNNER} /* BenchmarkRunner.swift in Sources */,
				{BF_MAC_MALLOC_C} /* DarwinMallocCountHost.c in Sources */,
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXSourcesBuildPhase section */

/* Begin PBXTargetDependency section */
		{DEP_ENGINE_FOR_IOS} /* PBXTargetDependency */ = {{
			isa = PBXTargetDependency;
			target = {T_ENGINE} /* PetrelNewCodableEngine */;
			targetProxy = {PROXY_ENGINE_FOR_IOS} /* PBXContainerItemProxy */;
		}};
		{DEP_ENGINE_FOR_MAC} /* PBXTargetDependency */ = {{
			isa = PBXTargetDependency;
			target = {T_ENGINE} /* PetrelNewCodableEngine */;
			targetProxy = {PROXY_ENGINE_FOR_MAC} /* PBXContainerItemProxy */;
		}};
/* End PBXTargetDependency section */

/* Begin XCBuildConfiguration section */
		{CFG_PROJECT_DEBUG} /* Debug */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				ALWAYS_SEARCH_USER_PATHS = NO;
				ARCHS = arm64;
				CLANG_ENABLE_MODULES = YES;
				CLANG_ENABLE_OBJC_ARC = YES;
				CODE_SIGN_STYLE = Automatic;
				COPY_PHASE_STRIP = NO;
				DEBUG_INFORMATION_FORMAT = dwarf;
				DEVELOPMENT_TEAM = {TEAM_ID};
				ENABLE_STRICT_OBJC_MSGSEND = YES;
				GCC_OPTIMIZATION_LEVEL = 0;
				MTL_FAST_MATH = YES;
				ONLY_ACTIVE_ARCH = YES;
				SWIFT_ACTIVE_COMPILATION_CONDITIONS = "DEBUG $(inherited)";
				SWIFT_OPTIMIZATION_LEVEL = "-Onone";
				SWIFT_VERSION = 6.0;
			}};
			name = Debug;
		}};
		{CFG_PROJECT_RELEASE} /* Release */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				ALWAYS_SEARCH_USER_PATHS = NO;
				ARCHS = arm64;
				CLANG_ENABLE_MODULES = YES;
				CLANG_ENABLE_OBJC_ARC = YES;
				CODE_SIGN_STYLE = Automatic;
				COPY_PHASE_STRIP = NO;
				DEBUG_INFORMATION_FORMAT = "dwarf-with-dsym";
				DEVELOPMENT_TEAM = {TEAM_ID};
				ENABLE_NS_ASSERTIONS = NO;
				ENABLE_STRICT_OBJC_MSGSEND = YES;
				GCC_OPTIMIZATION_LEVEL = 3;
				MTL_FAST_MATH = YES;
				SWIFT_COMPILATION_MODE = wholemodule;
				SWIFT_OPTIMIZATION_LEVEL = "-O";
				SWIFT_VERSION = 6.0;
			}};
			name = Release;
		}};
		{CFG_ENGINE_DEBUG} /* Debug */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				ALLOW_TARGET_PLATFORM_SPECIALIZATION = YES;
				DEAD_CODE_STRIPPING = YES;
				DEFINES_MODULE = YES;
				DYLIB_COMPATIBILITY_VERSION = 1;
				DYLIB_CURRENT_VERSION = 1;
				DYLIB_INSTALL_NAME_BASE = "@rpath";
				INFOPLIST_FILE = Engine/Info.plist;
				INSTALL_PATH = "@rpath";
				IPHONEOS_DEPLOYMENT_TARGET = 27.0;
				LD_RUNPATH_SEARCH_PATHS = (
					"$(inherited)",
					"@executable_path/Frameworks",
					"@loader_path/Frameworks",
				);
				MACH_O_TYPE = mh_dylib;
				MACOSX_DEPLOYMENT_TARGET = 27.0;
				OTHER_LDFLAGS = (
					"$(inherited)",
					"-Wl,-u,_petrel_nc_abi_version",
					"-Wl,-u,_petrel_nc_free_buffer",
					"-Wl,-u,_petrel_nc_verify_timeline",
					"-Wl,-u,_petrel_nc_verify_profile",
					"-Wl,-u,_petrel_nc_bench_timeline",
					"-Wl,-u,_petrel_nc_bench_profile",
					"-Wl,-u,_petrel_nc_bench_untyped",
					"-Wl,-u,_petrel_nc_decode_timeline_once",
					"-Wl,-u,_petrel_nc_profile_loop",
					"-Wl,-exported_symbol,_petrel_nc_*",
				);
				PRODUCT_BUNDLE_IDENTIFIER = blue.catbird.PetrelNewCodableEngine;
				PRODUCT_NAME = "$(TARGET_NAME:c99extidentifier)";
				SKIP_INSTALL = YES;
				SUPPORTED_PLATFORMS = "iphoneos iphonesimulator macosx";
				SUPPORTS_MACCATALYST = NO;
			}};
			name = Debug;
		}};
		{CFG_ENGINE_RELEASE} /* Release */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				ALLOW_TARGET_PLATFORM_SPECIALIZATION = YES;
				DEAD_CODE_STRIPPING = YES;
				DEFINES_MODULE = YES;
				DYLIB_COMPATIBILITY_VERSION = 1;
				DYLIB_CURRENT_VERSION = 1;
				DYLIB_INSTALL_NAME_BASE = "@rpath";
				INFOPLIST_FILE = Engine/Info.plist;
				INSTALL_PATH = "@rpath";
				IPHONEOS_DEPLOYMENT_TARGET = 27.0;
				LD_RUNPATH_SEARCH_PATHS = (
					"$(inherited)",
					"@executable_path/Frameworks",
					"@loader_path/Frameworks",
				);
				MACH_O_TYPE = mh_dylib;
				MACOSX_DEPLOYMENT_TARGET = 27.0;
				OTHER_LDFLAGS = (
					"$(inherited)",
					"-Wl,-u,_petrel_nc_abi_version",
					"-Wl,-u,_petrel_nc_free_buffer",
					"-Wl,-u,_petrel_nc_verify_timeline",
					"-Wl,-u,_petrel_nc_verify_profile",
					"-Wl,-u,_petrel_nc_bench_timeline",
					"-Wl,-u,_petrel_nc_bench_profile",
					"-Wl,-u,_petrel_nc_bench_untyped",
					"-Wl,-u,_petrel_nc_decode_timeline_once",
					"-Wl,-u,_petrel_nc_profile_loop",
					"-Wl,-exported_symbol,_petrel_nc_*",
				);
				PRODUCT_BUNDLE_IDENTIFIER = blue.catbird.PetrelNewCodableEngine;
				PRODUCT_NAME = "$(TARGET_NAME:c99extidentifier)";
				SKIP_INSTALL = YES;
				SUPPORTED_PLATFORMS = "iphoneos iphonesimulator macosx";
				SUPPORTS_MACCATALYST = NO;
			}};
			name = Release;
		}};
		{CFG_IOS_DEBUG} /* Debug */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME = AccentColor;
				GENERATE_INFOPLIST_FILE = NO;
				INFOPLIST_FILE = iOSApp/Info.plist;
				IPHONEOS_DEPLOYMENT_TARGET = 18.0;
				LD_RUNPATH_SEARCH_PATHS = (
					"$(inherited)",
					"@executable_path/Frameworks",
				);
				PRODUCT_BUNDLE_IDENTIFIER = blue.catbird.SerializationBench;
				PRODUCT_NAME = "$(TARGET_NAME)";
				SDKROOT = iphoneos;
				SUPPORTED_PLATFORMS = "iphoneos iphonesimulator";
				SWIFT_OBJC_BRIDGING_HEADER = Shared/DarwinMallocCountHost.h;
				TARGETED_DEVICE_FAMILY = "1,2";
			}};
			name = Debug;
		}};
		{CFG_IOS_RELEASE} /* Release */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME = AccentColor;
				GENERATE_INFOPLIST_FILE = NO;
				INFOPLIST_FILE = iOSApp/Info.plist;
				IPHONEOS_DEPLOYMENT_TARGET = 18.0;
				LD_RUNPATH_SEARCH_PATHS = (
					"$(inherited)",
					"@executable_path/Frameworks",
				);
				PRODUCT_BUNDLE_IDENTIFIER = blue.catbird.SerializationBench;
				PRODUCT_NAME = "$(TARGET_NAME)";
				SDKROOT = iphoneos;
				SUPPORTED_PLATFORMS = "iphoneos iphonesimulator";
				SWIFT_OBJC_BRIDGING_HEADER = Shared/DarwinMallocCountHost.h;
				TARGETED_DEVICE_FAMILY = "1,2";
			}};
			name = Release;
		}};
		{CFG_MAC_DEBUG} /* Debug */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				LD_RUNPATH_SEARCH_PATHS = (
					"$(inherited)",
					"@executable_path",
					"@executable_path/Frameworks",
				);
				MACOSX_DEPLOYMENT_TARGET = 15.0;
				PRODUCT_NAME = "$(TARGET_NAME)";
				SDKROOT = macosx;
				SUPPORTED_PLATFORMS = macosx;
				SWIFT_OBJC_BRIDGING_HEADER = Shared/DarwinMallocCountHost.h;
			}};
			name = Debug;
		}};
		{CFG_MAC_RELEASE} /* Release */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				LD_RUNPATH_SEARCH_PATHS = (
					"$(inherited)",
					"@executable_path",
					"@executable_path/Frameworks",
				);
				MACOSX_DEPLOYMENT_TARGET = 15.0;
				PRODUCT_NAME = "$(TARGET_NAME)";
				SDKROOT = macosx;
				SUPPORTED_PLATFORMS = macosx;
				SWIFT_OBJC_BRIDGING_HEADER = Shared/DarwinMallocCountHost.h;
			}};
			name = Release;
		}};
/* End XCBuildConfiguration section */

/* Begin XCConfigurationList section */
		{CL_PROJECT} /* Build configuration list for PBXProject "AppleRunner" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{CFG_PROJECT_DEBUG} /* Debug */,
				{CFG_PROJECT_RELEASE} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
		{CL_ENGINE} /* Build configuration list for PBXNativeTarget "PetrelNewCodableEngine" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{CFG_ENGINE_DEBUG} /* Debug */,
				{CFG_ENGINE_RELEASE} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
		{CL_IOS} /* Build configuration list for PBXNativeTarget "SerializationBenchApp" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{CFG_IOS_DEBUG} /* Debug */,
				{CFG_IOS_RELEASE} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
		{CL_MAC} /* Build configuration list for PBXNativeTarget "SerializationBenchMacHost" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{CFG_MAC_DEBUG} /* Debug */,
				{CFG_MAC_RELEASE} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
/* End XCConfigurationList section */

/* Begin XCLocalSwiftPackageReference section */
		{PKG_PETREL} /* XCLocalSwiftPackageReference "../../.." */ = {{
			isa = XCLocalSwiftPackageReference;
			relativePath = "../../..";
		}};
		{PKG_BENCH} /* XCLocalSwiftPackageReference ".." */ = {{
			isa = XCLocalSwiftPackageReference;
			relativePath = "..";
		}};
/* End XCLocalSwiftPackageReference section */

/* Begin XCSwiftPackageProductDependency section */
		{SPD_ENGINE_NEWCODABLE} /* NewCodableEngine */ = {{
			isa = XCSwiftPackageProductDependency;
			package = {PKG_BENCH} /* XCLocalSwiftPackageReference ".." */;
			productName = NewCodableEngine;
		}};
		{SPD_IOS_PETREL} /* Petrel */ = {{
			isa = XCSwiftPackageProductDependency;
			package = {PKG_PETREL} /* XCLocalSwiftPackageReference "../../.." */;
			productName = Petrel;
		}};
		{SPD_MAC_PETREL} /* Petrel */ = {{
			isa = XCSwiftPackageProductDependency;
			package = {PKG_PETREL} /* XCLocalSwiftPackageReference "../../.." */;
			productName = Petrel;
		}};
/* End XCSwiftPackageProductDependency section */
	}};
	rootObject = {PROJECT_ID} /* Project object */;
}}
"""

with open(os.path.join(PROJ_DIR, "project.pbxproj"), "w") as f:
    f.write(pbxproj)


def write_scheme(name: str, target_id: str, product_name: str):
    scheme = f"""<?xml version="1.0" encoding="UTF-8"?>
<Scheme
   LastUpgradeVersion = "2700"
   version = "1.7">
   <BuildAction
      parallelizeBuildables = "YES"
      buildImplicitDependencies = "YES">
      <BuildActionEntries>
         <BuildActionEntry
            buildForTesting = "YES"
            buildForRunning = "YES"
            buildForProfiling = "YES"
            buildForArchiving = "YES"
            buildForAnalyzing = "YES">
            <BuildableReference
               BuildableIdentifier = "primary"
               BlueprintIdentifier = "{target_id}"
               BuildableName = "{product_name}"
               BlueprintName = "{name}"
               ReferencedContainer = "container:AppleRunner.xcodeproj">
            </BuildableReference>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <LaunchAction
      buildConfiguration = "Release"
      selectedDebuggerIdentifier = ""
      selectedLauncherIdentifier = "Xcode.IDEFoundation.Launcher.PosixSpawn"
      launchStyle = "0"
      useCustomWorkingDirectory = "NO"
      ignoresPersistentStateOnLaunch = "NO"
      debugDocumentVersioning = "YES"
      debugServiceExtension = "internal"
      allowLocationSimulation = "YES">
      <BuildableProductRunnable
         runnableDebuggingMode = "0">
         <BuildableReference
            BuildableIdentifier = "primary"
            BlueprintIdentifier = "{target_id}"
            BuildableName = "{product_name}"
            BlueprintName = "{name}"
            ReferencedContainer = "container:AppleRunner.xcodeproj">
         </BuildableReference>
      </BuildableProductRunnable>
   </LaunchAction>
   <ProfileAction
      buildConfiguration = "Release"
      shouldUseLaunchSchemeArgsEnv = "YES"
      savedToolIdentifier = ""
      useCustomWorkingDirectory = "NO"
      debugDocumentVersioning = "YES">
      <BuildableProductRunnable
         runnableDebuggingMode = "0">
         <BuildableReference
            BuildableIdentifier = "primary"
            BlueprintIdentifier = "{target_id}"
            BuildableName = "{product_name}"
            BlueprintName = "{name}"
            ReferencedContainer = "container:AppleRunner.xcodeproj">
         </BuildableReference>
      </BuildableProductRunnable>
   </ProfileAction>
</Scheme>
"""
    with open(os.path.join(SCHEMES_DIR, f"{name}.xcscheme"), "w") as f:
        f.write(scheme)


write_scheme("SerializationBenchApp", T_IOS, "SerializationBenchApp.app")
write_scheme("SerializationBenchMacHost", T_MAC, "SerializationBenchMacHost")
print("Generated AppleRunner.xcodeproj successfully.")
