import Foundation

/// Whose sound belongs to a stage.
public enum StageSound {
    /// Of the processes with a window on the stage, those whose sound goes
    /// to the client. `shown`: the apps with a window of their own there,
    /// fetched or opened from one that was (a link in Mail opens in Safari,
    /// and its video is to be heard where it is seen). What belongs to one
    /// of them counts too.
    ///
    /// The other windows on the stage float, and say nothing about what the
    /// client listens to: a dictation app's bar follows the display in use,
    /// and its sounds are for the person at that Mac. A floating window of
    /// another process of a shown app (an open panel, a helper's palette)
    /// counts with the app, by the system's own word on who is responsible
    /// for the process, as for the sound itself (`AppSound.playing`).
    public static func apps(onStage: Set<Int32>, shown: Set<Int32>,
                            responsible: (Int32) -> Int32) -> Set<Int32> {
        guard !shown.isEmpty else { return [] }
        let others = onStage.subtracting(shown)
        guard !others.isEmpty else { return onStage }
        // A shown window may be a helper's, and the other the app's own.
        // Process 1 starts everything else and is no app.
        let families = shown.union(shown.map(responsible)).subtracting([0, 1])
        return onStage.intersection(shown).union(others.filter { families.contains($0) || families.contains(responsible($0)) })
    }
}
