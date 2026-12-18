//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//

import JellyfinAPI

struct VisionSession {
    let client: JellyfinClient
    let userID: String
    let username: String
}

struct MovieOptions: Hashable {
    enum Filter: Hashable {
        case all, watched, unwatched
    }

    enum Sort: Hashable {
        case name, added, year, rating, runtime
    }

    var filter: Filter = .all
    var sort: Sort = .name
    var descending: Bool = false
}

enum LibraryFeed: Hashable {
    case libraries
    case resume
    case latest
    case favorites
    case children(String)
    case movies(String, MovieOptions)
    case search(String)
}
