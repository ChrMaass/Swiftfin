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

enum LibraryFeed: Hashable {
    case libraries
    case resume
    case latest
    case favorites
    case children(String)
    case search(String)
}
