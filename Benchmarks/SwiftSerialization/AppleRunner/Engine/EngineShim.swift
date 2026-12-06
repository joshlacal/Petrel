import NewCodableEngine

/// Minimal anchor so `NewCodableEngine.o` is linked into `PetrelNewCodableEngine.framework`.
/// All `@_cdecl("petrel_nc_*")` entry points are exported directly from `NewCodableEngine.o`.
public func _petrelNewCodableEngineAnchor() -> Int32 {
    petrel_nc_abi_version()
}
