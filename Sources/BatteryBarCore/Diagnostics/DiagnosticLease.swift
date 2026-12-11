import Foundation

/// Synchronizes only Haris-owned operations; external apps remain outside this reservation table.
public final class DiagnosticLease {
    public enum Kind { case diskSpeed, networkSpeed, eject }
    public struct Token: Equatable {
        public let id: UUID
        public let kind: Kind
        public let device: UInt64?
    }
    private let lock = NSLock()
    private var benchmark: Token?
    private var devices: [UInt64: Token] = [:]
    private var observers:[UUID:()->Void]=[:]
    public init() {}
    private func available(_ kind:Kind,device:UInt64?)->Bool {
        if kind != .networkSpeed && (device == nil || device == 0) {return false}
        if kind == .networkSpeed && device != nil {return false}
        if kind != .eject && benchmark != nil {return false}
        if let device,devices[device] != nil {return false}
        return true
    }
    public func isAvailable(_ kind:Kind,device:UInt64? = nil)->Bool {
        lock.lock();defer{lock.unlock()};return available(kind,device:device)
    }
    public func observe(_ changed:@escaping()->Void)->UUID {
        lock.lock();defer{lock.unlock()};let id=UUID();observers[id]=changed;return id
    }
    public func removeObserver(_ id:UUID) {lock.lock();observers[id]=nil;lock.unlock()}
    public func acquire(_ kind: Kind, device: UInt64? = nil) -> Token? {
        lock.lock()
        guard available(kind,device:device) else{lock.unlock();return nil}
        let token=Token(id:UUID(),kind:kind,device:device)
        if kind != .eject {benchmark=token};if let device{devices[device]=token}
        let callbacks=Array(observers.values);lock.unlock();callbacks.forEach{$0()};return token
    }
    public func release(_ token: Token) {
        lock.lock();var changed=false
        if benchmark == token {benchmark=nil;changed=true}
        if let device=token.device,devices[device] == token {devices[device]=nil;changed=true}
        let callbacks=changed ? Array(observers.values):[];lock.unlock();callbacks.forEach{$0()}
    }
}
