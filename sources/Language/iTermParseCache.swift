//
//  iTermParseCache.swift
//  iTerm2SharedARC
//
//  Reuses the parse of a function-call invocation while the variables the parser
//  read still have the values they had.
//
//  The parser does not produce a pure syntax tree: -indirectValueWithPath:index:
//  looks variables up in the scope and stores their values in the tree. So a parse
//  can only be reused while every variable it read still has the same value. Each
//  entry records the names the parser read, through a recording scope, together
//  with their values; a lookup reads those names again and compares.
//
//  Reading the names through the caller's scope also records them when that scope
//  is itself a recording scope, so a cache hit leaves the same dependencies behind
//  as a parse would (the session title controller relies on this).
//
//  The cache holds at most `capacity` entries in total and evicts with SIEVE
//  (Zhang et al., NSDI 2024): entries sit in insertion order, a hit only sets a
//  visited bit, and eviction moves a hand from the oldest entry toward the newest,
//  clearing visited bits until it finds an entry that was not used since the hand
//  last passed. Title invocations, which are evaluated over and over, keep their
//  bit set and stay; an invocation used once, such as one a script builds with a
//  changing value in it, is evicted first. A session's entries are also dropped
//  when the session goes away.
//
//  Main thread only.
//

import Foundation

@objc(iTermParseCache)
final class iTermParseCache: NSObject {
    private final class Entry {
        let invocation: String
        let names: [String]
        let values: [NSObject]
        let call: iTermScriptFunctionCall
        var visited = false
        // Toward the oldest entry. The newest entry holds the chain.
        var older: Entry?
        // Toward the newest entry.
        weak var newer: Entry?

        init(invocation: String, names: [String], values: [NSObject], call: iTermScriptFunctionCall) {
            self.invocation = invocation
            self.names = names
            self.values = values
            self.call = call
        }
    }

    @objc(sharedInstance) static let shared = iTermParseCache()

    // A title invocation gets one entry per session and the window title another, so
    // this covers a few hundred sessions. A miss parses as before.
    static let defaultCapacity = 512

    let capacity: Int
    private(set) var count = 0
    // For tests.
    private(set) var hits = 0
    private(set) var misses = 0

    private var newest: Entry?
    private weak var oldest: Entry?
    private weak var hand: Entry?
    private var byInvocation = [String: [Entry]]()

    init(capacity: Int = iTermParseCache.defaultCapacity) {
        self.capacity = max(1, capacity)
        super.init()
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(sessionDidDealloc(_:)),
                                               name: NSNotification.Name(PTYSessionDidDealloc),
                                               object: nil)
    }

    /// Returns a function-call expression for `invocation` in `scope`, parsing only
    /// when no cached parse matches the scope's current values. Returns nil when the
    /// invocation is not cacheable; the caller then parses as before.
    @objc(parsedFunctionCallForInvocation:scope:)
    func parsedFunctionCall(invocation: String,
                            scope: iTermVariableScope?) -> iTermParsedExpression? {
        guard let scope, Thread.isMainThread, Self.canCache(invocation: invocation, scope: scope) else {
            return nil
        }
        if let entry = cachedEntry(invocation: invocation, scope: scope),
           let copy = entry.call.copyForReuse() {
            entry.visited = true
            hits += 1
            return iTermParsedExpression(functionCall: copy)
        }
        misses += 1
        let recorder = scope.recordingCopy()
        guard let expression = iTermExpressionParser.callParser().parse(invocation, scope: recorder) else {
            return nil
        }
        let names = (recorder.recordedReferences ?? []).map { $0.path }
        // Read through the caller's scope so a recording caller records the names,
        // as it would have had it parsed with its own scope.
        let values = names.map { Self.value(of: $0, in: scope) }
        // Only a single call whose arguments hold no nested calls can be reused.
        guard expression.expressionType == .functionCall,
              let call = expression.functionCall as iTermScriptFunctionCall?,
              let firstUse = call.copyForReuse() else {
            return expression
        }
        insert(Entry(invocation: invocation, names: names, values: values, call: call))
        return iTermParsedExpression(functionCall: firstUse)
    }

    @objc func removeAll() {
        while let entry = newest {
            remove(entry)
        }
    }

    /// Drops entries that read `sessionID` as a value, such as a closed session's
    /// title invocations.
    @objc(removeEntriesForSessionID:)
    func removeEntries(sessionID: String) {
        let id = sessionID as NSString
        var entry = newest
        while let current = entry {
            entry = current.older
            if current.values.contains(where: { $0.isEqual(id) }) {
                remove(current)
            }
        }
    }

    @objc private func sessionDidDealloc(_ notification: Notification) {
        guard let guid = notification.object as? String else {
            return
        }
        removeEntries(sessionID: guid)
    }

    // Placeholder scopes produce placeholders instead of values, and `&path`
    // arguments check writability at parse time, which the entry doesn't capture.
    private static func canCache(invocation: String, scope: iTermVariableScope) -> Bool {
        return !scope.usePlaceholders && !invocation.contains("&")
    }

    private static func value(of name: String, in scope: iTermVariableScope) -> NSObject {
        return (scope.value(forVariableName: name) as? NSObject) ?? NSNull()
    }

    private func cachedEntry(invocation: String, scope: iTermVariableScope) -> Entry? {
        guard let list = byInvocation[invocation] else {
            return nil
        }
        // Entries for one invocation usually read the same names (a title reads
        // session.id in every session), so look each name up once, not per entry.
        var current = [String: NSObject]()
        for entry in list {
            let matches = zip(entry.names, entry.values).allSatisfy { name, value in
                let now: NSObject
                if let known = current[name] {
                    now = known
                } else {
                    now = Self.value(of: name, in: scope)
                    current[name] = now
                }
                return now.isEqual(value)
            }
            if matches {
                return entry
            }
        }
        return nil
    }

    // MARK: - SIEVE

    private func insert(_ entry: Entry) {
        if count >= capacity {
            evict()
        }
        entry.older = newest
        newest?.newer = entry
        newest = entry
        if oldest == nil {
            oldest = entry
        }
        byInvocation[entry.invocation, default: []].append(entry)
        count += 1
    }

    private func evict() {
        var candidate = hand ?? oldest
        while let current = candidate, current.visited {
            current.visited = false
            candidate = current.newer ?? oldest
        }
        guard let victim = candidate else {
            return
        }
        hand = victim.newer
        remove(victim)
    }

    private func remove(_ entry: Entry) {
        if hand === entry {
            hand = entry.newer
        }
        if oldest === entry {
            oldest = entry.newer
        }
        entry.older?.newer = entry.newer
        if let newer = entry.newer {
            newer.older = entry.older
        } else {
            newest = entry.older
        }
        entry.older = nil
        entry.newer = nil
        if var list = byInvocation[entry.invocation] {
            list.removeAll { $0 === entry }
            byInvocation[entry.invocation] = list.isEmpty ? nil : list
        }
        count -= 1
    }
}
