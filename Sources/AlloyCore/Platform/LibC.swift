// The one place AlloyCore picks its libc. Files that need raw POSIX calls import Foundation and rely on this re-export.
#if canImport(Darwin)
@_exported import Darwin
#elseif canImport(Glibc)
@_exported import Glibc
#elseif canImport(Musl)
@_exported import Musl
#endif

/// Constants whose imported type differs by libc (glibc: `Int` macros; musl and Darwin: `Int32`), as the `Int32` the calls take.
public enum LibC {
    #if canImport(Glibc)
    public static let sockStream = Int32(SOCK_STREAM.rawValue)
    #else
    public static let sockStream = Int32(SOCK_STREAM)
    #endif
    public static let shutRD = Int32(SHUT_RD)
    public static let shutWR = Int32(SHUT_WR)
    public static let shutRDWR = Int32(SHUT_RDWR)
    #if canImport(Glibc)
    /// `posix_spawnattr_setflags` bit that makes the child a session leader (glibc hides the macro behind _GNU_SOURCE).
    public static let spawnSetsid = Int32(0x80)
    #else
    public static let spawnSetsid = Int32(POSIX_SPAWN_SETSID)
    #endif
}

/// Runs `body`, which starts a child process, with the calling thread's signal mask empty.
///
/// A child inherits the signal mask of the thread that spawns it, and on Linux libdispatch's worker threads (the ones
/// Swift concurrency and `DispatchQueue` run on) block nearly every signal. A child started from one of them has SIGTERM
/// blocked, so a stop signal stays pending and the child never ends. Foundation's `Process` on Linux does not reset the mask
/// (on macOS it does). The calling thread's own mask is restored afterwards. A no-op on macOS.
@inline(__always)
public func withDefaultSignalMask<T>(_ body: () throws -> T) rethrows -> T {
    #if os(Linux)
    var none = sigset_t(), saved = sigset_t()
    sigemptyset(&none)
    pthread_sigmask(SIG_SETMASK, &none, &saved)
    defer { pthread_sigmask(SIG_SETMASK, &saved, nil) }
    #endif
    return try body()
}
