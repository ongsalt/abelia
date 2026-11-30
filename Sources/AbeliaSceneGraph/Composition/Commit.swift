struct Commit {
    var dataChanges: [VisualID: VisualData] = [:]
    var childrenChanges: [VisualID: [VisualID]] = [:]
    var destroyed: [VisualID] = []

    // var animations: [VisualID: [PropertyKey: (any PropertyAnimation)?]] = [:]  // nil cancels
    // animation dont snap back, user see what they set, so render and model might be out of sync
}
