// Gab in pixels. When a day becomes complete he runs in along the bottom of the screen,
// bounces three times, stops in the middle with a thumbs up and says one of his recorded
// lines, then runs off. A tap anywhere or Esc sends him away early. Everything is drawn here
// from the pixel rows below (no images, no dependencies), and the sounds other than his
// voice are a few oscillator blips. Two preferences stay on the device: muted, and the last
// line heard, so that the next one is different.
//
// checkin.js calls prime() inside the tap that may complete the day, so that iOS lets sound
// play, then celebrate(), which resolves once he has gone.

// ---------------------------------------------------------------------------------------
// Settings
// ---------------------------------------------------------------------------------------

// Gab's own recordings, in docs/assets/audio/ (see README). The text is the speech bubble
// and what screen readers announce, so it must say what the recording says. A recording
// that is missing or cannot be played leaves the bubble on its own.
export const LINES = [
  { text: 'Bravissimo, that’s-a good job', src: 'assets/audio/gab-1.m4a' },
  { text: 'Mamma mia, what a day', src: 'assets/audio/gab-2.m4a' },
  { text: 'Forza, see you tomorrow', src: 'assets/audio/gab-3.m4a' },
];

const MUTE_KEY = 'aor_gab_muted';     // localStorage: '1' when muted
const LAST_KEY = 'aor_gab_last';      // localStorage: index of the last line heard

const BLIP_LEVEL = 0.12;              // peak gain of the blips, about -18 dB
const VOICE_LEVEL = 0.9;              // gain of the recordings (already normalised)
const AUDIO_IDLE_MS = 20000;          // a primed context nobody used is suspended after this

// Timeline, in seconds of animation (it stops while the tab is hidden)
const RUN_IN = 0.22;                  // running before the first hop
const HOPS = [                        // air time and height (sprite pixels) of each hop
  { air: 0.34, height: 24 },
  { air: 0.32, height: 19 },
  { air: 0.3, height: 14 },
];
const LAND = 0.09;                    // squash between hops
const LAST_LAND = 0.14;               // squash after the last hop
const VOICE_WAIT = 0.8;               // after landing, how long a slow recording is awaited
const NO_VOICE_HOLD = 2.5;            // thumbs up without a recording
const VOICE_DELAY = 0.18;             // the recording starts just after the thumbs-up blip
const AFTER_VOICE = 0.3;              // thumbs up kept after the recording ends
const WAVE = 0.35;                    // the wave before running off
const RUN_OFF = 0.55;
const FADE_MS = 180;                  // overlay fade in and out
const STILL_FADE_MS = 300;            // reduced motion: he only fades in and out
const RUN_FPS = 12;                   // running frames per second
const TALK_FPS = 8;                   // mouth movements per second while he speaks

// Sprite and stage, in sprite pixels
const SPRITE_W = 48;
const SPRITE_H = 64;
const STAGE_H = 92;                   // the band at the bottom of the screen he moves in
const GROUND = STAGE_H - 2;           // the row under his shoes

// ---------------------------------------------------------------------------------------
// The sprite: one palette letter per pixel, '.' transparent, rows cut after their last
// pixel. Drawn for this page from shapes and touched up by hand (the design script is not
// part of the site); the outline is already in the rows.
// ---------------------------------------------------------------------------------------

const PALETTE = {
  o: '#0a0b0e',
  H: '#22160f',
  h: '#3e2b21',
  s: '#ebc29c',
  S: '#cf9d74',
  L: '#f6dcc0',
  t: '#bf9c80',
  M: '#2a1c16',
  e: '#1c1411',
  w: '#fbf8f0',
  m: '#7a3128',
  r: '#c0685a',
  K: '#30333c',
  k: '#1d1f25',
  J: '#4f5461',
  g: '#e6c25a',
  D: '#22252d',
  d: '#17191e',
  A: '#d4ff3a',
  a: '#97b82a',
  W: '#ecebe4',
};

const FRAMES = {
  idle: [
    '................oooHHHHHHHHHHooo',
    '...............oHHHHHHHHHHHHHHHHo',
    '..............oHHHHHhhHHhhHHhhHHHo',
    '............oooHHHHhHHHhHHHhHHHHHooo',
    '...........oHHHHhhHHHHHHHHHHHHHHhhHHo',
    '...........oHHHhHHHHHHhhHHhhHHHhHHHHo',
    '...........oHHHHHHHHHhHHHhHHHHHHHHHHo',
    '............oHHHHHhhHHHHHHHHHHhhHHHo',
    '...........oHHHhhhHHHHHHHHHHHhHHHHhho',
    '...........oHHhHHHHHHHHHHHHHHHHHHhHHo',
    '...........oHHHHHossssHHHHssSSoHHHHHo',
    '...........oHHHHosssLLsssssssSSoHHHHo',
    '...........oHHHHssssssssssssssSSHHHHo',
    '...........oHHossssssssssssssssSSoHHo',
    '...........oHHssssssssssssssssssSSHHo',
    '...........oHHssMMMMMsssssssMMMMMSHHo',
    '............oosMMMMMMMsssssMMMMMMMoo',
    '............ossMsssssssssssssssssMSo',
    '...........ossssseeeesssssseeeesssSSo',
    '..........osssssssewssssSsssewsssssSSo',
    '..........osSssssSssSsssSssSssSssssSSo',
    '..........osSsssssssssssSssssssssssSSo',
    '..........osssssLLssssSsSssssssssssSSo',
    '...........ossssLsssssSSSSssssssssSSo',
    '............otssstsMMhMMMMhMMsssstSo',
    '.............ostsMMMMMMMMMMMMMMtSSo',
    '.............ossMMMMMMMMMMMMMMMMSto',
    '.............ostMmwwwwwwwwwwwwmMSSo',
    '..............osMtmwwwwwwwwwwmsMSo',
    '...............ossssmrrrrrrmssSto',
    '...............ostssstssstssstSSo',
    '.............ooKKsstsSSSSSStsSSKKoo',
    '............oKKKKKksstssstsSSkKKKKKo',
    '...........oKKKKkkkkksstssskkkkkKKKKo',
    '............oKKKKKkkkkkkkkkkkkKKKKKo',
    '............oooKKKKKWKKKKKKWKKKKKooo',
    '...........oKKKoKKKKWKKKKKKWKKKKoKKKo',
    '..........oKKKKKoKKKWKKKKKKWKKKoKKKKKo',
    '..........oKJKKKoKKKWKKKKKKWKKKoKJKKKo',
    '.........oKKJKKKoKKKWKKKKKKWKKKoKJKKKKo',
    '.........oKJKKKoKKKKWKKKKKKWKggKoKJKKKo',
    '.........oKJKKKoKKKKKKKKKKKKKggKoKJKKKo',
    '........oKJKKKKoKKKKKKKKKKKKKKKKoKKJKKKo',
    '........oKJKKKoKKKKKKKKKKKKKKKKKKoKJKKKo',
    '........oKJKKKoKKKKKKKKKKKKKKKKKKoKJKKKo',
    '........oKJKKKoKKkkkkkkkkkkkkkkKKoKJKKKo',
    '........oKJKKKoKKkKKKKKKKKKKKKkKKoKJKKKo',
    '........oKoooKoKKkKKKKKKKKKKKKkKKoKoooKo',
    '........oosssooKKkKKKKKKKKKKKKkKKoosssoo',
    '........osssssokkkkkkkkkkkkkkkkkkossssso',
    '........osssssokkkkkkkkkkkkkkkkkkossssso',
    '........osssSsoDDDDDDDDDDDDDDDDDDosssSso',
    '.........osssoDDDDDDDDDDDDDDDDDDDDossso',
    '..........ooooDDDDDDDDDddDDDDDDDDDoooo',
    '.............oDDDDDDDDDddDDDDDDDDDo',
    '.............oddddddddddddddddddddo',
    '..............ooosssssoooosssssooo',
    '................ossssso..ossssso',
    '................ossssso..ossssso',
    '...............ooWWWWso..oWWWWso',
    '..............oAAAWAAAo..oAAWAAoo',
    '..............oAAAAAAAaooaAAAAAAAo',
    '..............oAAAAAAAaooaAAAAAAAo',
    '..............oWWWWWWWWooWWWWWWWWo',
  ],
  run1: [
    '...................oooooooooo',
    '................oooHHHHHHHHHHooo',
    '...............oHHHHHHHHHHHHHHHHo',
    '..............oHHHHHhhHHhhHHhhHHHo',
    '............oooHHHHhHHHhHHHhHHHHHooo',
    '...........oHHHHhhHHHHHHHHHHHHHHhhHHo',
    '...........oHHHhHHHHHHhhHHhhHHHhHHHHo',
    '...........oHHHHHHHHHhHHHhHHHHHHHHHHo',
    '............oHHHHHhhHHHHHHHHHHhhHHHo',
    '...........oHHHhhhHHHHHHHHHHHhHHHHhho',
    '...........oHHhHHHHHHHHHHHHHHHHHHhHHo',
    '...........oHHHHHossssHHHHssSSoHHHHHo',
    '...........oHHHHosssLLsssssssSSoHHHHo',
    '...........oHHHHssssssssssssssSSHHHHo',
    '...........oHHossssssssssssssssSSoHHo',
    '...........oHHssssssssssssssssssSSHHo',
    '...........oHHssMMMMMsssssssMMMMMSHHo',
    '............oosMMMMMMMsssssMMMMMMMoo',
    '............ossMsssssssssssssssssMSo',
    '...........ossssseeeesssssseeeesssSSo',
    '..........osssssssewssssSsssewsssssSSo',
    '..........osSssssSssSsssSssSssSssssSSo',
    '..........osSsssssssssssSssssssssssSSo',
    '..........osssssLLssssSsSssssssssssSSo',
    '...........ossssLsssssSSSSssssssssSSo',
    '............otssstsMMhMMMMhMMsssstSo',
    '.............ostsMMMMMMMMMMMMMMtSSo',
    '.............ossMMMMMMMMMMMMMMMMSto',
    '.............ostMmwwwwwwwwwwwwmMSSo',
    '..............osMtmwwwwwwwwwwmsMSo',
    '...............ossssmrrrrrrmssSto',
    '...............ostssstssstssstSSo',
    '.............ooKKsstsSSSSSStsSSKKoo',
    '............oKKKKKksstssstsSSkKKKKKo',
    '...........oKKKKkkkkksstssskkkkkKKKKo',
    '............oKKKKKkkkkkkkkkkkkKKKKKo',
    '............oooKKKKKWKKKKKKWKKKKKooo',
    '...........osssoKKKKWKKKKKKWKKKKoKKKo',
    '..........osssssoKKKWKKKKKKWKKKoKKKKKo',
    '.........oosssssoKKKWKKKKKKWKKKoKJKKKKo',
    '........oKosssSsoKKKWKKKKKKWKKKoKKJKKKKo',
    '.......oKKJosssoKKKKWKKKKKKWKggKoKJJKKKoo',
    '......oKKJKKoooKKKKKKKKKKKKKKggKooKJJKKKo',
    '......oKJKKKKoKKKKKKKKKKKKKKKKKKKoKKJKKKKo',
    '......oKKKKKoKKKKKKKKKKKKKKKKKKKKkoKKJKKKo',
    '.......oKKKooKKKKKKKKKKKKKKKKKKKKkkoKJKKKo',
    '........ooo.oKKKKkkkkkkkkkkkkkkKKkkoKJoooKo',
    '............oKKKKkKKKKKKKKKKKKkKKkkooosssoo',
    '............oKKKKkKKKKKKKKKKKKkKKkkoossssso',
    '............oKKKKkKKKKKKKKKKKKkKKkkoossssso',
    '............okkkkkkkkkkkkkkkkkkkkkkoosssSso',
    '............okkkkkkkkkkkkkkkkkkkkkko.ossso',
    '.............oDDDDDDDDDDDDDDDDDDDDo...ooo',
    '.............oDDDDDDDDDddDDDDDDDDDo',
    '.............oDDDDDDDDDddDDDDDDDDDo',
    '.............oddddddddddddddddddddo',
    '..............ooosssssoooossssssssso',
    '...............ossssso....ossssWWWWo',
    '..............ossssso......osssAAWAAoo',
    '.............oWWWWso........ooaAAAAAAAo',
    '.............oAAWAAoo........oaAAAAAAAo',
    '............oaAAAAAAAo.......oWWWWWWWWo',
    '............oaAAAAAAAo........oooooooo',
    '............oWWWWWWWWo',
  ],
  run3: [
    '...................oooooooooo',
    '................oooHHHHHHHHHHooo',
    '...............oHHHHHHHHHHHHHHHHo',
    '..............oHHHHHhhHHhhHHhhHHHo',
    '............oooHHHHhHHHhHHHhHHHHHooo',
    '...........oHHHHhhHHHHHHHHHHHHHHhhHHo',
    '...........oHHHhHHHHHHhhHHhhHHHhHHHHo',
    '...........oHHHHHHHHHhHHHhHHHHHHHHHHo',
    '............oHHHHHhhHHHHHHHHHHhhHHHo',
    '...........oHHHhhhHHHHHHHHHHHhHHHHhho',
    '...........oHHhHHHHHHHHHHHHHHHHHHhHHo',
    '...........oHHHHHossssHHHHssSSoHHHHHo',
    '...........oHHHHosssLLsssssssSSoHHHHo',
    '...........oHHHHssssssssssssssSSHHHHo',
    '...........oHHossssssssssssssssSSoHHo',
    '...........oHHssssssssssssssssssSSHHo',
    '...........oHHssMMMMMsssssssMMMMMSHHo',
    '............oosMMMMMMMsssssMMMMMMMoo',
    '............ossMsssssssssssssssssMSo',
    '...........ossssseeeesssssseeeesssSSo',
    '..........osssssssewssssSsssewsssssSSo',
    '..........osSssssSssSsssSssSssSssssSSo',
    '..........osSsssssssssssSssssssssssSSo',
    '..........osssssLLssssSsSssssssssssSSo',
    '...........ossssLsssssSSSSssssssssSSo',
    '............otssstsMMhMMMMhMMsssstSo',
    '.............ostsMMMMMMMMMMMMMMtSSo',
    '.............ossMMMMMMMMMMMMMMMMSto',
    '.............ostMmwwwwwwwwwwwwmMSSo',
    '..............osMtmwwwwwwwwwwmsMSo',
    '...............ossssmrrrrrrmssSto',
    '...............ostssstssstssstSSo',
    '.............ooKKsstsSSSSSStsSSKKoo',
    '............oKKKKKksstssstsSSkKKKKKo',
    '...........oKKKKkkkkksstssskkkkkKKKKo',
    '............oKKKKKkkkkkkkkkkkkKKKKKo',
    '............oooKKKKKWKKKKKKWKKKKKooo',
    '...........oKKKoKKKKWKKKKKKWKKKKossso',
    '..........oKKKKKoKKKWKKKKKKWKKKossssso',
    '.........oKKJKKKoKKKWKKKKKKWKKKosssssoo',
    '........oKKJKKKKoKKKWKKKKKKWKKKosssSsoKo',
    '.......ooKJJKKKoKKKKWKKKKKKWKggKosssoKKKo',
    '.......oKJJKKKooKKKKKKKKKKKKKggKKoooJKKKKo',
    '......oKKJKKKKoKKKKKKKKKKKKKKKKKKkoKKJKKKo',
    '......oKJKKKKoKKKKKKKKKKKKKKKKKKKkkoKKKKKo',
    '......oKJKKKoKKKKKKKKKKKKKKKKKKKKkkooKKKo',
    '.....oKoooKKoKKKKkkkkkkkkkkkkkkKKkko.ooo',
    '.....oosssoooKKKKkKKKKKKKKKKKKkKKkko',
    '.....osssssooKKKKkKKKKKKKKKKKKkKKkko',
    '.....osssssooKKKKkKKKKKKKKKKKKkKKkko',
    '.....osssSsookkkkkkkkkkkkkkkkkkkkkko',
    '......ossso.okkkkkkkkkkkkkkkkkkkkkko',
    '.......ooo...oDDDDDDDDDDDDDDDDDDDDo',
    '.............oDDDDDDDDDddDDDDDDDDDo',
    '.............oDDDDDDDDDddDDDDDDDDDo',
    '.............oddddddddddddddddddddo',
    '.............ossssssssoooosssssooo',
    '............oWWWWsssso....ossssso',
    '............oAAWAAsso......ossssso',
    '...........oaAAAAAAAo.......oWWWWo',
    '...........oaAAAAAAAo.......oAAWAAoo',
    '...........oWWWWWWWWo......oaAAAAAAAo',
    '............oooooooo.......oaAAAAAAAo',
    '...........................oWWWWWWWWo',
  ],
  jump: [
    '................oooHHHHHHHHHHooo',
    '...............oHHHHHHHHHHHHHHHHo',
    '..............oHHHHHhhHHhhHHhhHHHo',
    '............oooHHHHhHHHhHHHhHHHHHooo',
    '...........oHHHHhhHHHHHHHHHHHHHHhhHHo',
    '...........oHHHhHHHHHHhhHHhhHHHhHHHHo',
    '...........oHHHHHHHHHhHHHhHHHHHHHHHHo',
    '............oHHHHHhhHHHHHHHHHHhhHHHo',
    '...........oHHHhhhHHHHHHHHHHHhHHHHhho',
    '...........oHHhHHHHHHHHHHHHHHHHHHhHHo',
    '...........oHHHHHossssHHHHssSSoHHHHHo',
    '...........oHHHHosssLLsssssssSSoHHHHo',
    '...........oHHHHssssssssssssssSSHHHHo',
    '...........oHHossssssssssssssssSSoHHo',
    '...........oHHssssssssssssssssssSSHHo',
    '...........oHHssMMMMMsssssssMMMMMSHHo',
    '............oosMMMMMMMsssssMMMMMMMoo',
    '............ossMsssssssssssssssssMSo',
    '...........ossssseeeesssssseeeesssSSo',
    '..........osssssssewssssSsssewsssssSSo',
    '.....ooo..osSssssSssSsssSssSssSssssSSo..ooo',
    '....ossso.osSsssssssssssSssssssssssSSo.ossso',
    '...osssssoosssssLLssssSsSssssssssssSSoossssso',
    '...ossssso.ossssLsssssSSSSssssssssSSo.ossssso',
    '...osssSso..otssstsMMhMMMMhMMsssstSo..osssSso',
    '...oosssoKo..ostsMMMMMMMMMMMMMMtSSo..oKosssoo',
    '....ooooKKo..ossMMMMMMMMMMMMMMMMSto..oKJoooo',
    '....oKJKKKKo.ostMmwwwwwwwwwwwwmMSSo.oKKJKKKo',
    '....oKKJKKKo..osMtmmmmmmmmmmmmsMSo..oKJKKKKo',
    '.....oKJKKKo...ossmmmrrrrrrmmmSto...oKJKKKo',
    '.....oKKJKKKo..ostsmmrrrrrrmmtSSo..oKJKKKKo',
    '......oKJKKKKooKKsstssstssstsSSKKooKKJKKKo',
    '......oKKJKKKKoKKKkssSSSSSSSSkKKKoKKJKKKKo',
    '.......oKKJKKKookkkkksstssskkkkkooKJKKKKo',
    '.......ooKJJKKKooKkkkkkkkkkkkkKooKJJKKKoo',
    '........ooKJKKKKoKKKWKKKKKKWKKKoKKJKKKoo',
    '.........oKKJKKKKoKKWKKKKKKWKKoKKJKKKKo',
    '..........oKKJKKKoKKWKKKKKKWKKoKJKKKKo',
    '...........oKKKKKoKKWKKKKKKWKKoKKKKKo',
    '............oKKKoKKKWKKKKKKWKKKoKKKo',
    '.............oooKKKKWKKKKKKWKggKooo',
    '............oKKKKKKKKKKKKKKKKggKKkko',
    '............oKKKKKKKKKKKKKKKKKKKKkko',
    '............oKKKKKKKKKKKKKKKKKKKKkko',
    '............oKKKKKKKKKKKKKKKKKKKKkko',
    '............oKKKKkkkkkkkkkkkkkkKKkko',
    '............oKKKKkKKKKKKKKKKKKkKKkko',
    '............oKKKKkKKKKKKKKKKKKkKKkko',
    '............oKKKKkKKKKKKKKKKKKkKKkko',
    '............okkkkkkkkkkkkkkkkkkkkkko',
    '............okkkkkkkkkkkkkkkkkkkkkko',
    '.............oDDDDDDDDDDDDDDDDDDDDo',
    '.............oDDDDDDDDDDDDDDDDDDDDo',
    '.............oDDDDDDDDDddDDDDDDDDDo',
    '.............oDDDDDDDDDddDDDDDDDDDo',
    '.............oddddddddddddddddddddo',
    '..............osWWWWoooooooWWWWsso',
    '.............oAAAWAAAo....oAAWAAoo',
    '.............oAAAAAAAao..oaAAAAAAAo',
    '.............oAAAAAAAao..oaAAAAAAAo',
    '.............oWWWWWWWWo..oWWWWWWWWo',
    '..............oooooooo....oooooooo',
    '',
    '',
  ],
  land: [
    '',
    '',
    '...................oooooooooo',
    '................oooHHHHHHHHHHooo',
    '...............oHHHHHHHHHHHHHHHHo',
    '..............oHHHHHhhHHhhHHhhHHHo',
    '............oooHHHHhHHHhHHHhHHHHHooo',
    '...........oHHHHhhHHHHHHHHHHHHHHhhHHo',
    '...........oHHHhHHHHHHhhHHhhHHHhHHHHo',
    '...........oHHHHHHHHHhHHHhHHHHHHHHHHo',
    '............oHHHHHhhHHHHHHHHHHhhHHHo',
    '...........oHHHhhhHHHHHHHHHHHhHHHHhho',
    '...........oHHhHHHHHHHHHHHHHHHHHHhHHo',
    '...........oHHHHHossssHHHHssSSoHHHHHo',
    '...........oHHHHosssLLsssssssSSoHHHHo',
    '...........oHHHHssssssssssssssSSHHHHo',
    '...........oHHossssssssssssssssSSoHHo',
    '...........oHHssssssssssssssssssSSHHo',
    '...........oHHssMMMMMsssssssMMMMMSHHo',
    '............oosMMMMMMMsssssMMMMMMMoo',
    '............ossMsssssssssssssssssMSo',
    '...........ossssseeeesssssseeeesssSSo',
    '..........osssssssewssssSsssewsssssSSo',
    '..........osSssssSssSsssSssSssSssssSSo',
    '..........osSsssssssssssSssssssssssSSo',
    '..........osssssLLssssSsSssssssssssSSo',
    '...........ossssLsssssSSSSssssssssSSo',
    '............otssstsMMhMMMMhMMsssstSo',
    '.............ostsMMMMMMMMMMMMMMtSSo',
    '.............ossMMMMMMMMMMMMMMMMSto',
    '.............ostMmwwwwwwwwwwwwmMSSo',
    '..............osMtmwwwwwwwwwwmsMSo',
    '...............ossssmrrrrrrmssSto',
    '...............ostssstssstssstSSo',
    '.............ooKKsstsSSSSSStsSSKKoo',
    '............oKKKKKksstssstsSSkKKKKKo',
    '...........oKKKKkkkkksstssskkkkkKKKKo',
    '............oKKKKKkkkkkkkkkkkkKKKKKo',
    '............oooKKKKKWKKKKKKWKKKKKooo',
    '...........oKKKoKKKKWKKKKKKWKKKKoKKKo',
    '..........oKKKKKoKKKWKKKKKKWKKKoKKKKKo',
    '.........ooKJKKKoKKKWKKKKKKWKKKoKJKKKoo',
    '.........oKJKKKKoKKKWKKKKKKWKKKoKKJKKKo',
    '........oKKJKKKoKKKKWKKKKKKWKggKoKJKKKKo',
    '........oKJKKKKoKKKKKKKKKKKKKggKoKKJKKKo',
    '.......oKKJKKKoKKKKKKKKKKKKKKKKKKoKJKKKKo',
    '.......oKJKKKooKKKKKKKKKKKKKKKKKKooKJKKKo',
    '.......oKJKKKoKKKKKKKKKKKKKKKKKKKkoKJKKKo',
    '.......oKJKKKoKKKkkkkkkkkkkkkkkKKkoKJKKKo',
    '........oKJKKKoKKkKKKKKKKKKKKKkKKoKJKKKo',
    '........oKoooKoKKkKKKKKKKKKKKKkKKoKoooKo',
    '........oosssooKKkKKKKKKKKKKKKkKKoosssoo',
    '........osssssokkkkkkkkkkkkkkkkkkossssso',
    '........osssssokkkkkkkkkkkkkkkkkkossssso',
    '........osssSsoDDDDDDDDDDDDDDDDDDosssSso',
    '.........osssoDDDDDDDDDDDDDDDDDDDDossso',
    '..........oooDDDDDDDDDDddDDDDDDDDDDooo',
    '.............oooooooooooooooooooooo',
    '............oddddddddddddddddddddddo',
    '...........oAAAWAAAsoooooooosAAWAAso',
    '...........oAAAAAAAao......oaAAAAAAAo',
    '...........oAAAAAAAao......oaAAAAAAAo',
    '...........oWWWWWWWWo......oWWWWWWWWo',
    '............oooooooo........oooooooo',
  ],
  thumb: [
    '................oooHHHHHHHHHHooo',
    '...............oHHHHHHHHHHHHHHHHo',
    '..............oHHHHHhhHHhhHHhhHHHo',
    '............oooHHHHhHHHhHHHhHHHHHooo',
    '...........oHHHHhhHHHHHHHHHHHHHHhhHHo',
    '...........oHHHhHHHHHHhhHHhhHHHhHHHHo',
    '...........oHHHHHHHHHhHHHhHHHHHHHHHHo',
    '............oHHHHHhhHHHHHHHHHHhhHHHo',
    '...........oHHHhhhHHHHHHHHHHHhHHHHhho',
    '...........oHHhHHHHHHHHHHHHHHHHHHhHHo',
    '...........oHHHHHossssHHHHssSSoHHHHHo',
    '...........oHHHHosssLLsssssssSSoHHHHo',
    '...........oHHHHssssssssssssssSSHHHHo',
    '...........oHHossssssssssssssssSSoHHo',
    '...........oHHssssssssssssssssssSSHHo',
    '...........oHHssMMMMMsssssssMMMMMSHHo',
    '............oosMMMMMMMsssssMMMMMMMoo',
    '............ossMsssssssssssssssssMSo',
    '...........ossssseeeesssssseeeesssSSo',
    '..........osssssssewssssSsssewsssssSSo',
    '..........osSssssSssSsssSssSssSssssSSo',
    '..........osSsssssssssssSssssssssssSSo',
    '..........osssssLLssssSsSssssssssssSSo',
    '...........ossssLsssssSSSSssssssssSSo',
    '............otssstsMMhMMMMhMMsssstSo',
    '.............ostsMMMMMMMMMMMMMMtSSo',
    '.............ossMMMMMMMMMMMMMMMMSto',
    '.............ostMmwwwwwwwwwwwwmMSSo',
    '..............osMtmwwwwwwwwwwmsMSo',
    '.....oo........ossssmrrrrrrmssSto',
    '....oLso.......ostssstssstssstSSo',
    '....osso.....ooKKsstsSSSSSStsSSKKoo',
    '....osso....oKKKKKksstssstsSSkKKKKKo',
    '...oossoooooKKKKkkkkksstssskkkkkKKKKo',
    '...osssssSo.oKKKKKkkkkkkkkkkkkKKKKKo',
    '...oSSSSSSo.oooKKKKKWKKKKKKWKKKKKooo',
    '...osssssSooKKKoKKKKWKKKKKKWKKKKoKKKo',
    '...oSSSSSSoKKKKKoKKKWKKKKKKWKKKoKKKKKo',
    '...osssssSoKJKKKoKKKWKKKKKKWKKKoKJKKKo',
    '....oSSSSoKJKKKKoKKKWKKKKKKWKKKoKJKKKKo',
    '.....ooooKJKKKKoKKKKWKKKKKKWKggKoKJKKKo',
    '.....oKJKJJKKKooKKKKKKKKKKKKKggKoKJKKKo',
    '.....oKJKJKKKooKKKKKKKKKKKKKKKKKoKKJKKKo',
    '.....oKJJKKKKoKKKKKKKKKKKKKKKKKKKoKJKKKo',
    '.....oKJKKKKoKKKKKKKKKKKKKKKKKKKKoKJKKKo',
    '.....oKKKKKooKKKKkkkkkkkkkkkkkkKKoKJKKKo',
    '......oKKKo.oKKKKkKKKKKKKKKKKKkKKoKJKKKo',
    '.......ooo..oKKKKkKKKKKKKKKKKKkKKoKoooKo',
    '............oKKKKkKKKKKKKKKKKKkKKoosssoo',
    '............okkkkkkkkkkkkkkkkkkkkossssso',
    '............okkkkkkkkkkkkkkkkkkkkossssso',
    '.............oDDDDDDDDDDDDDDDDDDDosssSso',
    '.............oDDDDDDDDDDDDDDDDDDDDossso',
    '.............oDDDDDDDDDddDDDDDDDDDoooo',
    '.............oDDDDDDDDDddDDDDDDDDDo',
    '.............oddddddddddddddddddddo',
    '..............ooosssssoooosssssooo',
    '................ossssso..ossssso',
    '................ossssso..ossssso',
    '...............ooWWWWso..oWWWWso',
    '..............oAAAWAAAo..oAAWAAoo',
    '..............oAAAAAAAaooaAAAAAAAo',
    '..............oAAAAAAAaooaAAAAAAAo',
    '..............oWWWWWWWWooWWWWWWWWo',
  ],
  talk: [
    '................oooHHHHHHHHHHooo',
    '...............oHHHHHHHHHHHHHHHHo',
    '..............oHHHHHhhHHhhHHhhHHHo',
    '............oooHHHHhHHHhHHHhHHHHHooo',
    '...........oHHHHhhHHHHHHHHHHHHHHhhHHo',
    '...........oHHHhHHHHHHhhHHhhHHHhHHHHo',
    '...........oHHHHHHHHHhHHHhHHHHHHHHHHo',
    '............oHHHHHhhHHHHHHHHHHhhHHHo',
    '...........oHHHhhhHHHHHHHHHHHhHHHHhho',
    '...........oHHhHHHHHHHHHHHHHHHHHHhHHo',
    '...........oHHHHHossssHHHHssSSoHHHHHo',
    '...........oHHHHosssLLsssssssSSoHHHHo',
    '...........oHHHHssssssssssssssSSHHHHo',
    '...........oHHossssssssssssssssSSoHHo',
    '...........oHHssssssssssssssssssSSHHo',
    '...........oHHssMMMMMsssssssMMMMMSHHo',
    '............oosMMMMMMMsssssMMMMMMMoo',
    '............ossMsssssssssssssssssMSo',
    '...........ossssseeeesssssseeeesssSSo',
    '..........osssssssewssssSsssewsssssSSo',
    '..........osSssssSssSsssSssSssSssssSSo',
    '..........osSsssssssssssSssssssssssSSo',
    '..........osssssLLssssSsSssssssssssSSo',
    '...........ossssLsssssSSSSssssssssSSo',
    '............otssstsMMhMMMMhMMsssstSo',
    '.............ostsMMMMMMMMMMMMMMtSSo',
    '.............ossMMMMMMMMMMMMMMMMSto',
    '.............ostMmwwwwwwwwwwwwmMSSo',
    '..............osMtmmmmmmmmmmmmsMSo',
    '.....oo........ossmmmrrrrrrmmmSto',
    '....oLso.......ostsmmrrrrrrmmtSSo',
    '....osso.....ooKKsstssstssstsSSKKoo',
    '....osso....oKKKKKkssSSSSSSSSkKKKKKo',
    '...oossoooooKKKKkkkkksstssskkkkkKKKKo',
    '...osssssSo.oKKKKKkkkkkkkkkkkkKKKKKo',
    '...oSSSSSSo.oooKKKKKWKKKKKKWKKKKKooo',
    '...osssssSooKKKoKKKKWKKKKKKWKKKKoKKKo',
    '...oSSSSSSoKKKKKoKKKWKKKKKKWKKKoKKKKKo',
    '...osssssSoKJKKKoKKKWKKKKKKWKKKoKJKKKo',
    '....oSSSSoKJKKKKoKKKWKKKKKKWKKKoKJKKKKo',
    '.....ooooKJKKKKoKKKKWKKKKKKWKggKoKJKKKo',
    '.....oKJKJJKKKooKKKKKKKKKKKKKggKoKJKKKo',
    '.....oKJKJKKKooKKKKKKKKKKKKKKKKKoKKJKKKo',
    '.....oKJJKKKKoKKKKKKKKKKKKKKKKKKKoKJKKKo',
    '.....oKJKKKKoKKKKKKKKKKKKKKKKKKKKoKJKKKo',
    '.....oKKKKKooKKKKkkkkkkkkkkkkkkKKoKJKKKo',
    '......oKKKo.oKKKKkKKKKKKKKKKKKkKKoKJKKKo',
    '.......ooo..oKKKKkKKKKKKKKKKKKkKKoKoooKo',
    '............oKKKKkKKKKKKKKKKKKkKKoosssoo',
    '............okkkkkkkkkkkkkkkkkkkkossssso',
    '............okkkkkkkkkkkkkkkkkkkkossssso',
    '.............oDDDDDDDDDDDDDDDDDDDosssSso',
    '.............oDDDDDDDDDDDDDDDDDDDDossso',
    '.............oDDDDDDDDDddDDDDDDDDDoooo',
    '.............oDDDDDDDDDddDDDDDDDDDo',
    '.............oddddddddddddddddddddo',
    '..............ooosssssoooosssssooo',
    '................ossssso..ossssso',
    '................ossssso..ossssso',
    '...............ooWWWWso..oWWWWso',
    '..............oAAAWAAAo..oAAWAAoo',
    '..............oAAAAAAAaooaAAAAAAAo',
    '..............oAAAAAAAaooaAAAAAAAo',
    '..............oWWWWWWWWooWWWWWWWWo',
  ],
  wave: [
    '................oooHHHHHHHHHHooo',
    '...............oHHHHHHHHHHHHHHHHo',
    '..............oHHHHHhhHHhhHHhhHHHo',
    '............oooHHHHhHHHhHHHhHHHHHooo',
    '...........oHHHHhhHHHHHHHHHHHHHHhhHHo',
    '...........oHHHhHHHHHHhhHHhhHHHhHHHHo',
    '...........oHHHHHHHHHhHHHhHHHHHHHHHHo',
    '............oHHHHHhhHHHHHHHHHHhhHHHo',
    '...........oHHHhhhHHHHHHHHHHHhHHHHhho',
    '...........oHHhHHHHHHHHHHHHHHHHHHhHHo',
    '...........oHHHHHossssHHHHssSSoHHHHHo',
    '...........oHHHHosssLLsssssssSSoHHHHo',
    '...........oHHHHssssssssssssssSSHHHHo',
    '...........oHHossssssssssssssssSSoHHo',
    '...........oHHssssssssssssssssssSSHHo',
    '...........oHHssMMMMMsssssssMMMMMSHHo....o.o',
    '............oosMMMMMMMsssssMMMMMMMoo...oososoo',
    '............ossMsssssssssssssssssMSo..ososososo',
    '...........ossssseeeesssssseeeesssSSo.ososososo',
    '..........osssssssewssssSsssewsssssSSoossssssso',
    '..........osSssssSssSsssSssSssSssssSSssssssssso',
    '..........osSsssssssssssSssssssssssSSsssssssSSo',
    '..........osssssLLssssSsSssssssssssSSoosssssSSo',
    '...........ossssLsssssSSSSssssssssSSo.osssssSSo',
    '............otssstsMMhMMMMhMMsssstSo..oKKKKKoo',
    '.............ostsMMMMMMMMMMMMMMtSSo...oKJKKKo',
    '.............ossMMMMMMMMMMMMMMMMSto..ooKJKKKo',
    '.............ostMmwwwwwwwwwwwwmMSSo..oKJKKKoo',
    '..............osMtmwwwwwwwwwwmsMSo...oKJKKKo',
    '...............ossssmrrrrrrmssSto...ooKJKKKo',
    '...............ostssstssstssstSSo...oKJKKKoo',
    '.............ooKKsstsSSSSSStsSSKKo.oKKJKKKo',
    '............oKKKKKksstssstsSSkKKKKoKKJKKKKo',
    '...........oKKKKkkkkksstssskkkkkKooKJKKKKo',
    '............oKKKKKkkkkkkkkkkkkKKooKJJKKKoo',
    '............oooKKKKKWKKKKKKWKKKKoKKJKKKoo',
    '...........oKKKoKKKKWKKKKKKWKKKoKKJKKKKo',
    '..........oKKKKKoKKKWKKKKKKWKKKoKJKKKKo',
    '..........oKJKKKoKKKWKKKKKKWKKKoKKKKKo',
    '.........oKKJKKKoKKKWKKKKKKWKKKKoKKKo',
    '.........oKJKKKoKKKKWKKKKKKWKggKKooo',
    '.........oKJKKKoKKKKKKKKKKKKKggKKkko',
    '........oKJKKKKoKKKKKKKKKKKKKKKKKkko',
    '........oKJKKKoKKKKKKKKKKKKKKKKKKkko',
    '........oKJKKKoKKKKKKKKKKKKKKKKKKkko',
    '........oKJKKKoKKkkkkkkkkkkkkkkKKkko',
    '........oKJKKKoKKkKKKKKKKKKKKKkKKkko',
    '........oKoooKoKKkKKKKKKKKKKKKkKKkko',
    '........oosssooKKkKKKKKKKKKKKKkKKkko',
    '........osssssokkkkkkkkkkkkkkkkkkkko',
    '........osssssokkkkkkkkkkkkkkkkkkkko',
    '........osssSsoDDDDDDDDDDDDDDDDDDDo',
    '.........osssoDDDDDDDDDDDDDDDDDDDDo',
    '..........ooooDDDDDDDDDddDDDDDDDDDo',
    '.............oDDDDDDDDDddDDDDDDDDDo',
    '.............oddddddddddddddddddddo',
    '..............ooosssssoooosssssooo',
    '................ossssso..ossssso',
    '................ossssso..ossssso',
    '...............ooWWWWso..oWWWWso',
    '..............oAAAWAAAo..oAAWAAoo',
    '..............oAAAAAAAaooaAAAAAAAo',
    '..............oAAAAAAAaooaAAAAAAAo',
    '..............oWWWWWWWWooWWWWWWWWo',
  ],
};
const RUN_CYCLE = ['run1', 'idle', 'run3', 'idle'];

let frameCanvases = null;

// The sprite's frames, for pages that draw Gab themselves (wrapped.js): {name: canvas}, each
// SPRITE_SIZE.width x SPRITE_SIZE.height, and the running cycle.
export const SPRITE_SIZE = { width: SPRITE_W, height: SPRITE_H };
export const RUN_FRAMES = RUN_CYCLE;

export function spriteFrames() {
  return frames();
}

// Every frame drawn once into its own SPRITE_W x SPRITE_H canvas.
function frames() {
  if (frameCanvases) {
    return frameCanvases;
  }
  const rgb = {};
  for (const [key, hex] of Object.entries(PALETTE)) {
    rgb[key] = [1, 3, 5].map((i) => parseInt(hex.slice(i, i + 2), 16));
  }

  frameCanvases = {};
  for (const [name, rows] of Object.entries(FRAMES)) {
    const canvas = document.createElement('canvas');
    canvas.width = SPRITE_W;
    canvas.height = SPRITE_H;
    const context = canvas.getContext('2d');
    const image = context.createImageData(SPRITE_W, SPRITE_H);
    rows.forEach((row, y) => {
      [...row].forEach((ch, x) => {
        if (rgb[ch]) {
          image.data.set([...rgb[ch], 255], (y * SPRITE_W + x) * 4);
        }
      });
    });
    context.putImageData(image, 0, 0);
    frameCanvases[name] = canvas;
  }
  return frameCanvases;
}

// ---------------------------------------------------------------------------------------
// Preferences
// ---------------------------------------------------------------------------------------

function isMuted() {
  try {
    return localStorage.getItem(MUTE_KEY) === '1';
  } catch (error) {
    return false;
  }
}

function storeMuted(muted) {
  try {
    if (muted) {
      localStorage.setItem(MUTE_KEY, '1');
    } else {
      localStorage.removeItem(MUTE_KEY);
    }
  } catch (error) {
    // Private browsing: muted for this visit only.
  }
}

// A line at random, never the one heard last time (when there is a choice).
function pickLine() {
  let last = -1;
  try {
    last = Number(localStorage.getItem(LAST_KEY) ?? -1);
  } catch (error) {
    // No memory: any line will do.
  }
  const choices = LINES.map((line, index) => index).filter((index) => index !== last);
  const pool = choices.length ? choices : LINES.map((line, index) => index);
  const index = pool[Math.floor(Math.random() * pool.length)];
  try {
    localStorage.setItem(LAST_KEY, String(index));
  } catch (error) {
    // Fine: the next line is random anyway.
  }
  return LINES[index];
}

// ---------------------------------------------------------------------------------------
// Sound: one AudioContext, created and resumed inside a tap (iOS needs that), blips made
// from oscillators, and the recordings decoded into buffers.
// ---------------------------------------------------------------------------------------

let audio = null;            // { context, out }
let idleTimer = 0;
const voices = new Map();    // src -> Promise<AudioBuffer | null>

// Call inside the tap that may complete the day. Cheap when nothing follows.
export function prime() {
  const Context = window.AudioContext || window.webkitAudioContext;
  if (isMuted() || !Context) {
    return;
  }
  // Play along with whatever the phone is already playing instead of stopping it (Safari
  // 16.4 and later; an 'ambient' sound also follows the silent switch).
  try {
    if (navigator.audioSession) {
      navigator.audioSession.type = 'ambient';
    }
  } catch (error) {
    // Older browsers: the default session.
  }
  if (!audio) {
    const context = new Context();
    const out = context.createGain();
    out.connect(context.destination);
    audio = { context, out };
  }
  const { context } = audio;
  if (context.state !== 'running') {
    context.resume().catch(() => {});
  }
  // Older iOS: a silent sample started inside the tap unlocks the context for good.
  const source = context.createBufferSource();
  source.buffer = context.createBuffer(1, 1, 22050);
  source.connect(context.destination);
  source.start(0);

  clearTimeout(idleTimer);
  if (!show) {
    idleTimer = setTimeout(sleepAudio, AUDIO_IDLE_MS);
  }
}

function sleepAudio() {
  if (audio && !show && audio.context.state === 'running') {
    audio.context.suspend().catch(() => {});
  }
}

// Leaving the page puts the sound to sleep at once, so that coming back to it never wakes it.
document.addEventListener('visibilitychange', () => {
  if (document.hidden) {
    clearTimeout(idleTimer);
    sleepAudio();
  }
});
window.addEventListener('pagehide', () => {
  clearTimeout(idleTimer);
  sleepAudio();
});

function soundOn() {
  return Boolean(audio) && !isMuted();
}

// Short original blips: [wave, start Hz, end Hz, start s, length s, level]
const BLIPS = {
  hop: [['triangle', 520, 380, 0, 0.07, 1]],
  land: [['triangle', 140, 80, 0, 0.05, 0.8]],
  thumb: [['square', 784, 784, 0, 0.05, 0.45], ['square', 1175, 1175, 0.06, 0.08, 0.45]],
};

function blip(name) {
  if (!soundOn()) {
    return;
  }
  const { context, out } = audio;
  const now = context.currentTime;
  for (const [type, from, to, at, length, level] of BLIPS[name]) {
    const oscillator = context.createOscillator();
    const gain = context.createGain();
    oscillator.type = type;
    oscillator.frequency.setValueAtTime(from, now + at);
    oscillator.frequency.exponentialRampToValueAtTime(to, now + at + length);
    gain.gain.setValueAtTime(0.0001, now + at);
    gain.gain.exponentialRampToValueAtTime(BLIP_LEVEL * level, now + at + 0.008);
    gain.gain.exponentialRampToValueAtTime(0.0001, now + at + length);
    oscillator.connect(gain);
    gain.connect(out);
    oscillator.start(now + at);
    oscillator.stop(now + at + length + 0.02);
  }
}

// The decoded recording, or null when it is missing (404), unreadable or sound is off.
function loadVoice(src) {
  if (!audio || !src) {
    return Promise.resolve(null);
  }
  if (!voices.has(src)) {
    const { context } = audio;
    voices.set(src, fetch(src)
      .then((response) => {
        if (!response.ok) {
          throw new Error(`${src}: ${response.status}`);
        }
        return response.arrayBuffer();
      })
      // The callback form: older Safari has no promise from decodeAudioData.
      .then((data) => new Promise((resolve, reject) => {
        context.decodeAudioData(data, resolve, reject);
      }))
      .catch(() => {
        voices.delete(src);
        return null;
      }));
  }
  return voices.get(src);
}

function playVoice(buffer) {
  const { context, out } = audio;
  const source = context.createBufferSource();
  const gain = context.createGain();
  source.buffer = buffer;
  gain.gain.value = VOICE_LEVEL;
  source.connect(gain);
  gain.connect(out);
  source.start(context.currentTime + VOICE_DELAY);
  return source;
}

// ---------------------------------------------------------------------------------------
// The overlay: built here, so a page cached from before Gab is never affected
// ---------------------------------------------------------------------------------------

const STYLE = `
.gab-overlay {
  position: fixed; inset: 0; z-index: 45; overflow: hidden;
  background: rgba(12, 14, 17, 0.5); cursor: pointer;
  touch-action: none; user-select: none; -webkit-user-select: none;
  -webkit-tap-highlight-color: transparent;
}
.gab-band {
  position: absolute; left: 0; right: 0;
  bottom: calc(10px + env(safe-area-inset-bottom, 0px));
}
.gab-stage {
  display: block; image-rendering: pixelated; image-rendering: crisp-edges;
}
.gab-bubble {
  position: absolute; left: 0; bottom: 0; visibility: hidden;
  max-width: min(320px, calc(100vw - 24px)); padding: 8px 14px 9px;
  background: #f3f1ea; color: #0c0e11;
  font-family: var(--serif, Georgia, serif); font-size: 19px; line-height: 1.25;
  text-align: center;
  clip-path: polygon(4px 0, calc(100% - 4px) 0, calc(100% - 4px) 4px, 100% 4px,
    100% calc(100% - 4px), calc(100% - 4px) calc(100% - 4px), calc(100% - 4px) 100%,
    4px 100%, 4px calc(100% - 4px), 0 calc(100% - 4px), 0 4px, 4px 4px);
}
.gab-tail {
  position: absolute; left: 0; bottom: 0; width: 4px; height: 4px; visibility: hidden;
  background: #f3f1ea;
  box-shadow: 4px 0 #f3f1ea, 8px 0 #f3f1ea, 0 4px #f3f1ea, 4px 4px #f3f1ea, 0 8px #f3f1ea;
}
.gab-bubble.on, .gab-tail.on { visibility: visible; animation: gab-pop 150ms steps(3) both; }
.gab-bubble { transform-origin: 50% 100%; }
@keyframes gab-pop {
  from { transform: scale(0.6); opacity: 0; }
  to { transform: none; opacity: 1; }
}
.gab-mute {
  position: absolute; z-index: 1;
  top: calc(12px + env(safe-area-inset-top, 0px));
  right: calc(12px + env(safe-area-inset-right, 0px));
  display: grid; place-items: center; width: 44px; height: 44px; padding: 0;
  border: 1px solid #2a2f37; border-radius: 6px; background: #14171c; color: #f3f1ea;
  cursor: pointer;
}
.gab-mute[aria-pressed="true"] { color: #a7abb3; }
.gab-mute svg { width: 20px; height: 20px; shape-rendering: crispEdges; }
.gab-live {
  position: absolute; width: 1px; height: 1px; margin: -1px; overflow: hidden;
  clip: rect(0 0 0 0); white-space: nowrap;
}
@media (prefers-reduced-motion: reduce) {
  .gab-bubble.on, .gab-tail.on { animation: none; }
}
`;

// A pixel speaker, with waves when the sound is on and a cross when it is off.
const SPEAKER = 'M2 7h3V13H2zM5 6h2v8H5zM7 4h2v12H7zM9 2h2v16H9z';
const WAVES = 'M13 8h2v4h-2zM15 5h2v2h-2zM15 13h2v2h-2zM17 7h2v6h-2z';
const CROSS = 'M13 7h2v2h-2zM17 7h2v2h-2zM15 9h2v2h-2zM13 11h2v2h-2zM17 11h2v2h-2z';

let dom = null;

function buildDom() {
  if (dom) {
    return dom;
  }
  const style = document.createElement('style');
  style.textContent = STYLE;
  document.head.append(style);

  // Announcements live outside the overlay, so they exist before anything is said.
  const live = document.createElement('div');
  live.className = 'gab-live';
  live.setAttribute('aria-live', 'polite');
  document.body.append(live);

  const overlay = document.createElement('div');
  overlay.className = 'gab-overlay';
  overlay.hidden = true;

  const band = document.createElement('div');
  band.className = 'gab-band';
  const stage = document.createElement('canvas');
  stage.className = 'gab-stage';
  stage.setAttribute('aria-hidden', 'true');
  const bubble = document.createElement('p');
  bubble.className = 'gab-bubble';
  bubble.setAttribute('aria-hidden', 'true');
  const tail = document.createElement('span');
  tail.className = 'gab-tail';
  tail.setAttribute('aria-hidden', 'true');
  band.append(stage, tail, bubble);

  const mute = document.createElement('button');
  mute.type = 'button';
  mute.className = 'gab-mute';
  mute.setAttribute('aria-label', 'Mute Gab');
  mute.addEventListener('click', (event) => {
    event.stopPropagation();
    setMuted(!isMuted());
  });

  overlay.append(band, mute);
  // A tap anywhere else sends him away. The whole tap lands on the overlay, so nothing
  // underneath is pressed.
  overlay.addEventListener('click', () => skip());
  document.body.append(overlay);

  dom = { overlay, band, stage, bubble, tail, mute, live };
  renderMute();
  return dom;
}

function renderMute() {
  const muted = isMuted();
  dom.mute.setAttribute('aria-pressed', String(muted));
  dom.mute.innerHTML = '<svg viewBox="0 0 20 20" aria-hidden="true">'
    + `<path fill="currentColor" d="${SPEAKER}${muted ? CROSS : WAVES}"/></svg>`;
}

function setMuted(muted) {
  storeMuted(muted);
  if (dom) {
    renderMute();
  }
  if (muted) {
    stopVoice();
    if (audio) {
      audio.out.gain.value = 0;
    }
  } else {
    prime();            // the tap on the button is the gesture iOS wants
    if (audio) {
      audio.out.gain.value = 1;
    }
  }
}

// ---------------------------------------------------------------------------------------
// The show
// ---------------------------------------------------------------------------------------

let show = null;             // the one running, or null

// The run in as segments: run, then each hop followed by a squash.
function runInPlan() {
  const plan = [{ kind: 'run', length: RUN_IN }];
  HOPS.forEach((hop, index) => {
    plan.push({ kind: 'air', length: hop.air, height: hop.height });
    plan.push({ kind: 'land', length: index === HOPS.length - 1 ? LAST_LAND : LAND });
  });
  return plan;
}

function stageScale() {
  const width = window.innerWidth;
  return width <= 760 ? 3 : 4;
}

function stillWanted() {
  return FORCE_STILL || window.matchMedia('(prefers-reduced-motion: reduce)').matches;
}

// Gab's moment. Resolves when he has gone (or was sent away). Never rejects.
export function celebrate() {
  if (show) {
    return show.done;
  }
  const parts = buildDom();
  clearTimeout(idleTimer);
  if (audio && !isMuted()) {
    audio.out.gain.value = 1;
    if (audio.context.state !== 'running') {
      audio.context.resume().catch(() => {});
    }
  }

  const line = pickLine();
  const still = stillWanted();
  const plan = runInPlan();
  let finish;
  show = {
    line,
    still,
    plan,
    runIn: plan.reduce((sum, part) => sum + part.length, 0),
    t: 0,
    last: null,
    phase: still ? 'pose' : 'in',
    segment: -1,
    poseAt: 0,
    holdUntil: Infinity,
    voice: 'loading',            // then an AudioBuffer, or null
    source: null,
    talkAt: 0,
    talkUntil: 0,
    offAt: 0,
    dust: [],
    raf: 0,
    done: new Promise((resolve) => {
      finish = resolve;
    }),
  };
  show.finish = finish;

  loadVoice(soundOn() ? line.src : null).then((buffer) => {
    if (show && show.line === line) {
      show.voice = buffer;
    }
  });

  parts.bubble.textContent = line.text;
  parts.bubble.classList.remove('on');
  parts.tail.classList.remove('on');
  parts.overlay.hidden = false;
  fade(parts.overlay, 0, 1, still ? STILL_FADE_MS : FADE_MS);
  sizeStage();

  document.addEventListener('keydown', onKey, true);
  document.addEventListener('visibilitychange', onVisibility);
  window.addEventListener('resize', sizeStage);
  show.raf = requestAnimationFrame(tick);
  return show.done;
}

// Ends the show early: a tap, Esc, or checkin.js giving up on him.
export function skip() {
  if (show && show.phase !== 'gone') {
    end();
  }
}

function onKey(event) {
  if (event.key === 'Escape') {
    event.preventDefault();
    event.stopPropagation();
    skip();
  }
}

function onVisibility() {
  if (!audio || !show) {
    return;
  }
  if (document.visibilityState === 'hidden') {
    audio.context.suspend().catch(() => {});
  } else {
    audio.context.resume().catch(() => {});
  }
}

function sizeStage() {
  if (!show) {
    return;
  }
  const scale = stageScale();
  const width = Math.ceil(window.innerWidth / scale);
  const { stage } = dom;
  if (stage.width !== width || show.scale !== scale) {
    stage.width = width;
    stage.height = STAGE_H;
    stage.style.width = `${width * scale}px`;
    stage.style.height = `${STAGE_H * scale}px`;
    show.scale = scale;
  }
}

function stopVoice() {
  if (show && show.source) {
    try {
      show.source.stop();
    } catch (error) {
      // Already over.
    }
    show.source = null;
    show.talkUntil = 0;
  }
}

function tick(now) {
  const s = show;
  if (!s || s.phase === 'gone') {
    return;
  }
  // Frame time, capped so that time spent in a hidden tab does not count.
  const dt = s.last === null ? 0 : Math.min(0.05, (now - s.last) / 1000);
  s.last = now;
  s.t += dt;

  const width = dom.stage.width;
  const middle = Math.round((width - SPRITE_W) / 2);
  let x = middle;
  let lift = 0;
  let frame = 'thumb';

  if (s.phase === 'in') {
    ({ x, lift, frame } = runningIn(s, middle));
  }
  if (s.phase === 'pose') {
    frame = posing(s);
  }
  if (s.phase === 'off') {
    const t = s.t - s.offAt;
    if (t < WAVE) {
      frame = 'wave';
    } else {
      const p = Math.min(1, (t - WAVE) / RUN_OFF);
      x = Math.round(middle + p * p * (width - middle + 2));
      frame = RUN_CYCLE[Math.floor(t * RUN_FPS) % RUN_CYCLE.length];
      if (p >= 1) {
        end();
        return;
      }
    }
  }

  draw(x, lift, frame, dt);
  s.raf = requestAnimationFrame(tick);
}

// Running in from the left, three hops, a squash after each.
function runningIn(s, middle) {
  const start = -SPRITE_W;
  const travel = s.runIn - LAST_LAND;
  const p = Math.min(1, s.t / travel);
  const x = Math.round(start + (middle - start) * (1 - (1 - p) * (1 - p)));

  let elapsed = 0;
  let index = 0;
  while (index < s.plan.length - 1 && s.t >= elapsed + s.plan[index].length) {
    elapsed += s.plan[index].length;
    index += 1;
  }
  const part = s.plan[index];
  const local = Math.min(1, (s.t - elapsed) / part.length);

  if (index !== s.segment) {
    s.segment = index;
    if (part.kind === 'air') {
      blip('hop');
    } else if (part.kind === 'land') {
      blip('land');
      puff(s, x);
    }
  }

  if (s.t >= s.runIn) {
    startPose(s);
    return { x: middle, lift: 0, frame: 'thumb' };
  }
  if (part.kind === 'air') {
    return { x, lift: Math.round(part.height * 4 * local * (1 - local)), frame: 'jump' };
  }
  if (part.kind === 'land') {
    return { x, lift: 0, frame: 'land' };
  }
  return { x, lift: 0, frame: RUN_CYCLE[Math.floor(s.t * RUN_FPS) % RUN_CYCLE.length] };
}

function startPose(s) {
  s.phase = 'pose';
  s.poseAt = s.t;
}

// Thumbs up, the bubble and the recording; then he waves and runs off.
function posing(s) {
  const t = s.t - s.poseAt;

  if (!dom.bubble.classList.contains('on')) {
    dom.bubble.classList.add('on');
    dom.tail.classList.add('on');
    dom.live.textContent = `Gab: ${s.line.text}`;
    if (!s.still) {
      blip('thumb');
    }
  }

  // The recording plays if it is ready soon enough; otherwise the bubble stays on its own.
  if (s.holdUntil === Infinity) {
    if (s.voice && s.voice !== 'loading' && soundOn() && t <= VOICE_WAIT) {
      s.source = playVoice(s.voice);
      s.talkAt = s.t + VOICE_DELAY;
      s.talkUntil = s.talkAt + s.voice.duration;
      s.holdUntil = s.talkUntil + AFTER_VOICE;
    } else if (s.voice === null || !soundOn() || t > VOICE_WAIT) {
      s.holdUntil = s.poseAt + NO_VOICE_HOLD;
    }
  }

  if (s.t >= s.holdUntil) {
    if (s.still) {
      end();
      return 'thumb';
    }
    s.phase = 'off';
    s.offAt = s.t;
    dom.bubble.classList.remove('on');
    dom.tail.classList.remove('on');
    return 'wave';
  }

  const talking = !s.still && s.t >= s.talkAt && s.t < s.talkUntil
    && Math.floor(s.t * TALK_FPS) % 2 === 1;
  return talking ? 'talk' : 'thumb';
}

// A few grey pixels kicked up on landing.
function puff(s, x) {
  for (let i = 0; i < 6; i += 1) {
    const side = i % 2 === 0 ? -1 : 1;
    s.dust.push({
      x: x + SPRITE_W / 2 + side * (9 + Math.random() * 6),
      y: GROUND - 1 - Math.random() * 3,
      vx: side * (20 + Math.random() * 26),
      vy: -(6 + Math.random() * 12),
      life: 0.32,
    });
  }
}

function draw(x, lift, frame, dt) {
  const s = show;
  const context = dom.stage.getContext('2d');
  context.imageSmoothingEnabled = false;
  context.clearRect(0, 0, dom.stage.width, STAGE_H);

  // A soft patch of ground under him, smaller while he is in the air.
  const shadow = Math.max(14, 30 - lift);
  const centre = x + SPRITE_W / 2;
  context.fillStyle = 'rgba(243, 241, 234, 0.08)';
  context.fillRect(Math.round(centre - shadow / 2) + 2, GROUND, shadow - 4, 1);
  context.fillRect(Math.round(centre - shadow / 2), GROUND + 1, shadow, 1);

  // Dust
  s.dust = s.dust.filter((p) => {
    p.life -= dt;
    p.x += p.vx * dt;
    p.y += p.vy * dt;
    p.vy += 40 * dt;
    if (p.life <= 0) {
      return false;
    }
    context.fillStyle = `rgba(167, 171, 179, ${Math.min(1, p.life / 0.2).toFixed(2)})`;
    context.fillRect(Math.round(p.x), Math.round(p.y), 1, 1);
    return true;
  });

  const top = GROUND - SPRITE_H - lift;
  context.drawImage(frames()[frame], x, top);

  // The bubble over his head, kept on screen.
  if (dom.bubble.classList.contains('on')) {
    const scale = s.scale;
    const bubbleWidth = dom.bubble.offsetWidth;
    const head = (x + SPRITE_W / 2) * scale;
    const left = Math.max(12, Math.min(window.innerWidth - 12 - bubbleWidth,
      head - bubbleWidth / 2));
    // The tail (three pixel steps, 12 px tall) points at his hair, the bubble sits on it.
    const tailBottom = (STAGE_H - top) * scale + 16;
    dom.tail.style.left = `${Math.round(head - 6)}px`;
    dom.tail.style.bottom = `${tailBottom}px`;
    dom.bubble.style.left = `${Math.round(left)}px`;
    dom.bubble.style.bottom = `${tailBottom + 4}px`;
  }
}

function end() {
  const s = show;
  s.phase = 'gone';
  cancelAnimationFrame(s.raf);
  stopVoice();
  document.removeEventListener('keydown', onKey, true);
  document.removeEventListener('visibilitychange', onVisibility);
  window.removeEventListener('resize', sizeStage);

  const { overlay } = dom;
  // The overlay keeps catching taps while it fades, then goes.
  const length = s.still ? STILL_FADE_MS : FADE_MS;
  fade(overlay, 1, 0, length);
  setTimeout(() => {
    overlay.hidden = true;
    dom.bubble.classList.remove('on');
    dom.tail.classList.remove('on');
    dom.live.textContent = '';
    show = null;
    if (audio) {
      idleTimer = setTimeout(sleepAudio, 1000);
    }
    s.finish();
  }, length);
}

// An opacity fade with the Web Animations API, which the page's reduced-motion rule for CSS
// transitions leaves alone: the still version fades in and out as well.
function fade(node, from, to, length) {
  node.style.opacity = String(to);
  if (typeof node.animate === 'function') {
    node.animate([{ opacity: from }, { opacity: to }], { duration: length, easing: 'linear' });
  }
}

// ---------------------------------------------------------------------------------------
// Preview (also on the live site; it only plays the animation and changes no data):
// ?gab=1 adds a button that plays him, ?gab=still the reduced-motion version, ?gab=sheet
// shows every frame enlarged.
// ---------------------------------------------------------------------------------------

const PREVIEW = new URLSearchParams(location.search).get('gab');
const FORCE_STILL = PREVIEW === 'still';

if (PREVIEW === 'sheet') {
  const sheet = document.createElement('canvas');
  const names = Object.keys(FRAMES);
  const zoom = 6;
  sheet.width = names.length * (SPRITE_W + 4) * zoom;
  sheet.height = (SPRITE_H + 4) * zoom;
  sheet.style.cssText = 'position:fixed;left:8px;top:8px;z-index:99;background:#0c0e11;'
    + 'max-width:calc(100vw - 16px);image-rendering:pixelated;border:1px solid #2a2f37';
  const context = sheet.getContext('2d');
  context.imageSmoothingEnabled = false;
  names.forEach((name, i) => {
    context.drawImage(frames()[name], (i * (SPRITE_W + 4) + 2) * zoom, 2 * zoom,
      SPRITE_W * zoom, SPRITE_H * zoom);
  });
  document.body.append(sheet);
} else if (PREVIEW) {
  const button = document.createElement('button');
  button.type = 'button';
  button.textContent = 'Preview Gab';
  button.style.cssText = 'position:fixed;left:8px;bottom:8px;z-index:40;font:inherit;'
    + 'font-size:15px;padding:6px 10px;background:#14171c;color:#f3f1ea;'
    + 'border:1px dashed #d4ff3a;border-radius:6px';
  button.addEventListener('click', () => {
    prime();
    celebrate();
  });
  document.body.append(button);
}
