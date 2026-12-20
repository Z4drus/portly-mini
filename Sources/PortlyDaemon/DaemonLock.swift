import Darwin
import Foundation

/// One daemon per configuration folder. Two CLIs that find no daemon at the
/// same moment each start one: the second takes no lock and leaves at once.
///
/// An exclusive `flock` on `portlyd.lock`, held as long as the descriptor is
/// open, so it goes away with the process however the process ends. The
/// descriptor is close-on-exec and children get none of the daemon's
/// descriptors anyway: a server left behind by a crash cannot hold the lock.
struct DaemonLock {
    enum Outcome {
        case acquired(DaemonLock)
        case heldElsewhere
        case failed(String)
    }

    let fileDescriptor: Int32

    static func acquire(at url: URL) -> Outcome {
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else {
            return .failed("cannot open \(url.path): \(String(cString: strerror(errno)))")
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(descriptor)
            return code == EWOULDBLOCK
                ? .heldElsewhere
                : .failed("cannot lock \(url.path): \(String(cString: strerror(code)))")
        }
        // The pid is for people reading the file; the lock is what counts.
        let pid = "\(getpid())\n"
        _ = ftruncate(descriptor, 0)
        _ = pid.withCString { pwrite(descriptor, $0, strlen($0), 0) }
        return .acquired(DaemonLock(fileDescriptor: descriptor))
    }
}
