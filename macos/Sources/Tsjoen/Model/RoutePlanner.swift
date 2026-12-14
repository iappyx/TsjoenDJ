import SwiftUI
import TsjoenCore
import TsjoenDesign

/// A way from what plays to a track the DJ wants to reach, in steps that each mix well.
struct Route {
    let target: Track
    /// What is still to come, each judged against the one before; the target is last.
    var steps: [NextTrack]
    /// Tracks in between, as planned.
    var between: Int
    /// The track the route started from, for the curve.
    let start: Track
    /// The name of the planned set this plays, in order; `nil` for a route that was found.
    var set: String? = nil
}

/// The route planner: finding a route, following it, changing it.
extension Assistant {
    /// Most tracks a route has in between.
    static let longestRoute = 8

    /// Finds a way from what plays (or is loaded) to `target`, with `between` tracks in between, or
    /// as many as it takes.
    func planRoute(to target: Track, between: Int? = nil) {
        guard let library = model.library else { return }
        // Right after a load the suggestions may not have looked yet.
        guard let from = followed?.track ?? basis else {
            return model.tell("Load a track first: the route starts from what plays.", "point.topleft.down.to.point.bottomright.curvepath", problem: true)
        }
        guard from.id != target.id else {
            return model.tell("“\(target.title)” is what plays now.", "point.topleft.down.to.point.bottomright.curvepath")
        }
        guard from.analyzed, target.analyzed else {
            let waiting = from.analyzed ? target : from
            return model.tell("“\(waiting.title)” is not analysed yet, so its tempo and key are not known. Try again in a moment.", "point.topleft.down.to.point.bottomright.curvepath", problem: true)
        }
        let skip = Array(model.playedTonight.union(unreadable).subtracting([from.id, target.id]))
        isPlanning = true
        Task {
            let (found, missing) = await Task.detached(priority: .userInitiated) {
                let found = try? library.planRoute(from: from.id, to: target.id, between: between.map(UInt32.init), skip: skip)
                return (found, (try? library.missingCount()) ?? 0)
            }.value
            isPlanning = false
            guard let found = found ?? nil else {
                let how = between.map { "with \($0) \($0 == 1 ? "track" : "tracks") in between" } ?? "with up to \(Self.longestRoute) tracks in between"
                let one = missing == 1
                let lost = one ? "1 track was not found and is" : "\(missing) tracks were not found and are"
                let place = one ? "it is" : "they are"
                let why = missing > 0 ? "\(lost) left out: connect the drive \(place) on." : "Tempo or key are too far apart."
                return model.tell("There is no way from “\(from.title)” to “\(target.title)” \(how) in your music. \(why)", "point.topleft.down.to.point.bottomright.curvepath", problem: true)
            }
            withAnimation(Motion.move) { route = Route(target: target, steps: found.steps, between: Int(found.between), start: from) }
            refresh()
        }
    }

    /// The same target with one track more or less in between.
    func changeRoute(by delta: Int) {
        guard let route, route.set == nil, !isPlanning else { return }
        let between = min(max(route.between + delta, 0), Self.longestRoute)
        if between != route.between { planRoute(to: route.target, between: between) }
    }

    func stopRoute() {
        withAnimation(Motion.move) { route = nil }
        refresh()
    }

    /// A track of the route started playing: what came before it is done.
    func arrive(at id: Int64) {
        guard var route, let i = route.steps.firstIndex(where: { $0.track.id == id }) else { return }
        route.steps.removeFirst(i + 1)
        if route.steps.isEmpty {
            self.route = nil
            model.tell(route.set.map { "That was the last track of “\($0)”." } ?? "You reached “\(route.target.title)”.", "flag.checkered")
        } else {
            self.route = route
        }
    }

    /// Tracks that could take the place of step `index`: they fit the track before and after it.
    func alternatives(at index: Int) async -> [NextTrack] {
        guard let route, let library = model.library, route.steps.indices.contains(index), index < route.steps.count - 1 else { return [] }
        let before = index == 0 ? (basis ?? route.start).id : route.steps[index - 1].track.id
        let after = route.steps[index + 1].track.id
        let skip = Array(model.playedTonight.union(unreadable)) + route.steps.map(\.track.id) + [route.start.id]
        return await Task.detached(priority: .userInitiated) { (try? library.routeBridges(before: before, after: after, skip: skip, count: 8)) ?? [] }.value
    }

    /// Puts `track` in the place of step `index`; the step after it is judged again.
    func swap(at index: Int, with step: NextTrack) {
        guard var route, route.steps.indices.contains(index), let library = model.library else { return }
        route.steps[index] = step
        if index + 1 < route.steps.count, let next = try? library.routeStep(from: step.track.id, to: route.steps[index + 1].track.id) {
            route.steps[index + 1] = next
        }
        withAnimation(Motion.move) { self.route = route }
        refresh()
    }

    /// Keeps the route as a crate, in its order.
    func saveRoute() {
        guard let route else { return }
        let name = "Route to \(route.target.title)"
        guard let crate = model.browser.createCrate(name) else { return }
        model.browser.add(route.steps.map(\.track.id), to: crate)
        model.tell("Saved the route as the crate “\(name)”", "shippingbox.fill")
    }
}
