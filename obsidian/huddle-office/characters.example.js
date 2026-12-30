// Copy this file to characters.js (next to main.js, in the plugin's folder) to give the two bosses
// and "me" a look of your own. Every key is optional: what you leave out stays a plain figure.
//
//   svg     for the flat and the tilted view: the markup of one <svg> element as a string.
//           Bosses are drawn 64 x 80, "me" 72 x 96. An image works too:
//           '<svg viewBox="0 0 64 80" width="64" height="80"><image href="data:image/png;base64,..." width="64" height="80"/></svg>'
//   parts   a boss in the free-camera view: a function that returns spheres, each
//           [radius, colour, x, y, z, scaleX, scaleY, scaleZ, turn]. It is given [-1, 1] for parts
//           that come in pairs. The figure stands on y = 0 and is about 0.9 tall.
//   figure  "me" in the free-camera view: a function that is given three.js (the classes in
//           three.lib.js) and returns a Group that sits on y = 0.
//
// Use only pictures you made or are allowed to use.
module.exports = {
  bear: {
    svg: '<svg viewBox="0 0 64 80" width="64" height="80"><circle cx="32" cy="30" r="22" fill="#8d6e63"/><rect x="14" y="48" width="36" height="28" rx="10" fill="#8d6e63"/></svg>',
    parts: () => [[0.24, 0x8d6e63, 0, 0.26, 0], [0.2, 0x8d6e63, 0, 0.62, 0]],
  },
  // duck: { svg: '...', parts: s => [...] },
  // me: { svg: '...', figure: T => new T.Group() },
}
