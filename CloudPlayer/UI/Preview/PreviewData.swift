#if DEBUG
import Foundation

/// Sample content for SwiftUI previews (Debug builds only).
///
/// The tracks are public SoundCloud tracks, so their artwork and waveforms load in the canvas. The
/// listener, the commenters, their comments and the playlist are made up.
enum PreviewData {
    static let tracks: [SCTrack] = decode(tracksJSON)

    /// A six-minute track with artwork, a waveform and a description.
    static var track: SCTrack { tracks[0] }
    /// An hour-long mix.
    static var longTrack: SCTrack { tracks[2] }
    /// A cover with outlined lettering at its edges.
    static var lineArtTrack: SCTrack { tracks.first { $0.title.contains("Exhale") } ?? track }
    /// A verified artist with an avatar.
    static var artist: SCUser { track.user! }

    static let listener: SCUser = decode(#"""
    {"id": 900001, "username": "night_listener", "full_name": "Night Listener", "permalink": "night_listener",
     "followers_count": 128, "followings_count": 342, "track_count": 0, "city": "Kraków", "country_code": "PL"}
    """#)

    static let comments: [SCComment] = decode(#"""
    [{"id": 1, "body": "this drop 🔥", "timestamp": 64000, "created_at": "2024-05-02T21:14:00Z",
      "user": {"id": 900002, "username": "loopkeeper"}},
     {"id": 2, "body": "Been looking for this edit for years, finally found it again.", "timestamp": 151000,
      "created_at": "2024-06-11T09:02:00Z", "user": {"id": 900003, "username": "mira.k"}},
     {"id": 3, "body": "the bassline here", "timestamp": 238000, "created_at": "2024-08-20T23:40:00Z",
      "user": {"id": 900004, "username": "tape_hiss"}},
     {"id": 4, "body": "perfect for a late train home", "timestamp": 301000,
      "created_at": "2025-01-03T18:25:00Z", "user": {"id": 900001, "username": "night_listener"}}]
    """#)

    static let playlist = SCPlaylist(
        id: 900100,
        title: "Late Train Home",
        artworkURL: tracks[1].artworkURL,
        description: "Slow, warm and a little blue. Things to play after midnight.",
        isAlbum: false,
        trackCount: tracks.count,
        duration: tracks.reduce(0) { $0 + $1.duration },
        likesCount: 42,
        sharing: "public",
        user: listener,
        tracks: tracks.map { SCTrackOrStub(id: $0.id, fullTrack: $0) }
    )

    static let update = AvailableUpdate(
        id: "v0.2.0",
        channel: .stable,
        displayVersion: "0.2.0",
        downloadURL: URL(string: "https://example.com/CloudPlayer.zip")!,
        expectedSHA256: nil,
        releaseNotesURL: URL(string: "https://example.com/releases/v0.2.0")!
    )

    private static func decode<T: Decodable>(_ json: String) -> T {
        do {
            return try JSONDecoder().decode(T.self, from: Data(json.utf8))
        } catch {
            fatalError("PreviewData: \(error)")
        }
    }

    private static let tracksJSON = #"""
[
 {
  "id": 61331925,
  "title": "Nicolas Jaar - And I Say (Xinobi Edit)",
  "permalink_url": "https://soundcloud.com/xinobi/nicolas-jaar-and-i-say-xinobi",
  "artwork_url": "https://i1.sndcdn.com/artworks-000031108897-4jupq6-large.jpg",
  "duration": 379945,
  "full_duration": 379960,
  "genre": "Deep House ",
  "waveform_url": "https://wave.sndcdn.com/1jm6YxAjPq1r_m.json",
  "playback_count": 5911348,
  "likes_count": 115402,
  "reposts_count": 13013,
  "comment_count": 1421,
  "created_at": "2012-09-27T06:27:43Z",
  "description": "\"And I Say\" is one of my favorite tracks produced by Nicolas Jaar. I made this edit as a dj tool for myself but decided to share with you. \r\n\r\nenjoy.\r\n\r\nX.\r\n\r\nConnect @\r\nhttp://www.facebook.com/xinobimusic\r\nhttp://www.beatport.com/artist/xinobi/82950\r\nhttp://soundcloud.com/xinobi",
  "user": {
   "id": 23555,
   "username": "XINOBI",
   "full_name": "",
   "permalink": "xinobi",
   "permalink_url": "https://soundcloud.com/xinobi",
   "avatar_url": "https://i1.sndcdn.com/avatars-ww1mi2GgvFyYdP9Q-V07Ofg-large.jpg",
   "followers_count": 45384,
   "verified": true
  }
 },
 {
  "id": 38529922,
  "title": "Dubliners (2008)",
  "permalink_url": "https://soundcloud.com/nicolas-jaar/dubliners",
  "artwork_url": "https://i1.sndcdn.com/artworks-000019322889-s6prwj-large.jpg",
  "duration": 531403,
  "full_duration": 531689,
  "genre": "2008",
  "waveform_url": "https://wave.sndcdn.com/9bwyeVe46On9_m.json",
  "playback_count": 990148,
  "likes_count": 12412,
  "reposts_count": 1160,
  "comment_count": 253,
  "created_at": "2012-03-03T04:39:55Z",
  "description": "conceived fall 2007/winter 2008",
  "user": {
   "id": 12881211,
   "username": "Nicolás Jaar",
   "full_name": "",
   "permalink": "nicolas-jaar",
   "permalink_url": "https://soundcloud.com/nicolas-jaar",
   "avatar_url": "https://i1.sndcdn.com/avatars-000373776023-in8q9a-large.jpg",
   "followers_count": 424670,
   "city": "",
   "verified": true
  }
 },
 {
  "id": 1710044883,
  "title": "Fish & Chips Mixtape 3",
  "permalink_url": "https://soundcloud.com/kketnaa/fish-chips-mixtape-3",
  "artwork_url": "https://i1.sndcdn.com/artworks-Ga86AGH3NJrLC6Yf-jxoz1A-large.jpg",
  "duration": 3611220,
  "full_duration": 3611220,
  "genre": "Bassline",
  "waveform_url": "https://wave.sndcdn.com/DzCGLsyqsJph_m.json",
  "playback_count": 145,
  "likes_count": 7,
  "reposts_count": 1,
  "comment_count": 0,
  "created_at": "2024-01-06T11:46:37Z",
  "description": "",
  "user": {
   "id": 266870270,
   "username": "KKETNAA",
   "full_name": "",
   "permalink": "kketnaa",
   "permalink_url": "https://soundcloud.com/kketnaa",
   "avatar_url": "https://i1.sndcdn.com/avatars-AwDtilQ58WDoKKOc-gF5CJA-large.jpg",
   "followers_count": 32,
   "verified": false
  }
 },
 {
  "id": 2127092517,
  "title": "Truancy Volume 353: james K",
  "permalink_url": "https://soundcloud.com/truants/truancy-volume-353-james-k",
  "artwork_url": "https://i1.sndcdn.com/artworks-yDzRJSpA4IAzHAzd-X9etuw-large.png",
  "duration": 4455673,
  "full_duration": 4455654,
  "genre": "Electronic",
  "waveform_url": "https://wave.sndcdn.com/VeYqvKaKH9Kp_m.json",
  "playback_count": 13302,
  "likes_count": 1267,
  "reposts_count": 91,
  "comment_count": 80,
  "created_at": "2025-07-09T12:51:57Z",
  "description": "Interview: https://truantsblog.com/2025/truancy-volume-353-james-k/ \n\nSoundcloud: @jamesk_1\n\nWith her forthcoming album ‘Friend’ set for release on @ad93rec in September, james K weaves memory and emotional directness into a sprawling map of love, euphoria, and intentful listening.\n\nMusic by Conna Haraway, Idoplumes, Terra Utopia, Marco Shuttle, Akio & Okihide, Marina Herlop, Carmen Villain, Konduku, MARMO, Pugilist, Pod & more...\n\nAccess the download and full tracklist (TBC) on our Patreon (patreon.com/truants). However if you need anything leave us a nice comment here with @jamesk_1 tagged and either of us will get back to you with an ID! Your support helps cover all our costs allows Truants to continue running as a non-profit and ad-free platform.",
  "user": {
   "id": 1767375,
   "username": "TRUANTS",
   "full_name": "TRUANTS",
   "permalink": "truants",
   "permalink_url": "https://soundcloud.com/truants",
   "avatar_url": "https://i1.sndcdn.com/avatars-eJYGlNVdHAG6yGMQ-7fIX1g-large.jpg",
   "followers_count": 36614,
   "city": "",
   "verified": true
  }
 },
 {
  "id": 1236159703,
  "title": "Spread Your Wings",
  "permalink_url": "https://soundcloud.com/squid-desert/spread-your-wings",
  "artwork_url": "https://i1.sndcdn.com/artworks-l93xZK9qzoY9fmlY-wAnF9A-large.png",
  "duration": 167462,
  "full_duration": 167445,
  "genre": "Hip-hop & Rap",
  "waveform_url": "https://wave.sndcdn.com/hQv5Ph4pdMei_m.json",
  "playback_count": 138823,
  "likes_count": 3362,
  "reposts_count": 11,
  "comment_count": 37,
  "created_at": "2022-03-21T13:59:19Z",
  "description": "full compiled yandhi album made from lots of full songs leaks and snippets i found around youtube and the internet",
  "user": {
   "id": 644333223,
   "username": "nathan",
   "full_name": "squid desert",
   "permalink": "squid-desert",
   "permalink_url": "https://soundcloud.com/squid-desert",
   "avatar_url": "https://i1.sndcdn.com/avatars-ccaLwU6HhbMprqro-mNlfTw-large.jpg",
   "followers_count": 962,
   "city": "",
   "verified": false
  }
 },
 {
  "id": 145284118,
  "title": "bladee - dragonfly (prod. team rockit)",
  "permalink_url": "https://soundcloud.com/gravityboys/bladee-dragonfly",
  "artwork_url": "https://i1.sndcdn.com/artworks-000076879249-rf6czy-large.jpg",
  "duration": 143194,
  "full_duration": 143268,
  "genre": "fallen",
  "waveform_url": "https://wave.sndcdn.com/cTYaMDykN4MA_m.json",
  "playback_count": 442828,
  "likes_count": 7252,
  "reposts_count": 514,
  "comment_count": 201,
  "created_at": "2014-04-18T09:35:46Z",
  "description": "BUY/LISTEN: http://www.sincerelyyours.se/yours0206.php\r\n\r\n@teamrockit4ever\r\n@bladeecity\r\n\r\nFLY AWAY",
  "user": {
   "id": 1993059,
   "username": "drain gang",
   "full_name": "D&G",
   "permalink": "gravityboys",
   "permalink_url": "https://soundcloud.com/gravityboys",
   "avatar_url": "https://i1.sndcdn.com/avatars-000272566386-zbhnpl-large.jpg",
   "followers_count": 131026,
   "city": "",
   "verified": true
  }
 },
 {
  "id": 336113132,
  "title": "Gotta Get This Money",
  "permalink_url": "https://soundcloud.com/skuccimusic/gotta-get-this-money",
  "artwork_url": "https://i1.sndcdn.com/artworks-000254984042-ola88b-large.jpg",
  "duration": 188354,
  "full_duration": 188386,
  "genre": "PHONK",
  "waveform_url": "https://wave.sndcdn.com/hDubDdqhm1RF_m.json",
  "playback_count": 478896,
  "likes_count": 8885,
  "reposts_count": 655,
  "comment_count": 158,
  "created_at": "2017-08-03T16:58:10Z",
  "description": "So you know I'm trappin' stupid hard",
  "user": {
   "id": 79205508,
   "username": "skucci",
   "full_name": "Pierre",
   "permalink": "skuccimusic",
   "permalink_url": "https://soundcloud.com/skuccimusic",
   "avatar_url": "https://i1.sndcdn.com/avatars-X6FIhViTMNgllXvA-okWZow-large.jpg",
   "followers_count": 9083,
   "city": "",
   "verified": false
  }
 },
 {
  "id": 927028918,
  "title": "MRD - Reach My Hand [Exhale]",
  "permalink_url": "https://soundcloud.com/theforgottenrec/mrd-reach-my-hand-exhale",
  "artwork_url": "https://i1.sndcdn.com/artworks-lTwO9rMhj95gFUMa-HJyZaA-large.jpg",
  "duration": 444916,
  "full_duration": 444918,
  "genre": "Techno",
  "waveform_url": "https://wave.sndcdn.com/DUcVyvGvfJjv_m.json",
  "playback_count": 180146,
  "likes_count": 6128,
  "reposts_count": 326,
  "comment_count": 175,
  "created_at": "2020-11-11T00:46:03Z",
  "description": "Artist: MRD\nTitle: Reach My Hand\nÁlbum: \"Exhale VA001\" EP\nLabel: Exhale  \nFormat: Digital             \nRelease: November 13th, 2020\nBuy link: https://bit.ly/2I0y0fo\n\nEXHALE's much anticipated first release continues the legacy of the EXHALE event series with a fifteen original track compilation featuring old and new friends from each avenue of the underground. With a shared love of rave culture, the label is a platform for the forward-thinking while simultaneously paying homage to foundations of techno. With this in mind, Amelie gathers familiar faces and upcoming artists to deliver the future sounds of techno.\n\nMore information and promos: info@tforgotten.org\nFollow us on Instagram: https://bit.ly/3dIwmu6\nPayPal donations here: https://bit.ly/TFDonative\n\nDISCLAIMER: All tracks are loaded in low quality for promotional purposes only and with purchase links to respect the label and the artists.\n\nFOLLOW US: \n\nWebsite: https://www.tforgotten.org\nYoutube: https://goo.gl/MNiXdG\nInstagram: https://goo.gl/NwLscp\nFacebook: https://goo.gl/DWJBmK\nTwitter: https://goo.gl/b3TJgt",
  "user": {
   "id": 1439292,
   "username": "The Forgotten",
   "full_name": "www.tforgotten.com",
   "permalink": "theforgottenrec",
   "permalink_url": "https://soundcloud.com/theforgottenrec",
   "avatar_url": "https://i1.sndcdn.com/avatars-ZzpMQyNR5yg8rgKi-YG0pYQ-large.jpg",
   "followers_count": 23272,
   "city": "Mexico City",
   "country_code": "MX",
   "verified": true
  }
 }
]
"""#
}

extension AppController {
    /// A signed-out controller for previews, with a paused queue: `nowPlaying` current (the first
    /// sample track by default, `position` seconds in), one track queued up next and the rest of
    /// the samples as the "Likes" context. Nil leaves nothing playing. Caches go to a scratch
    /// folder, so previews never read or write the app's own.
    @MainActor
    static func preview(nowPlaying: SCTrack? = PreviewData.track, position: Double = 95) -> AppController {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("CloudPlayerPreviews", isDirectory: true)
        let app = AppController(cache: APICache(directory: scratch))
        if let nowPlaying {
            let rest = PreviewData.tracks.filter { $0.id != nowPlaying.id }
            app.audio.restore(PlaybackQueue.Snapshot(
                history: [],
                current: nowPlaying,
                userUpNext: Array(rest.prefix(1)),
                contextQueue: Array(rest.dropFirst()),
                autoplayQueue: [],
                contextTitle: "Likes",
                shuffle: false,
                repeatMode: .none,
                unshuffledContext: Array(rest.dropFirst()),
                fullContextSnapshot: PreviewData.tracks
            ), position: position)
        }
        return app
    }
}
#endif
