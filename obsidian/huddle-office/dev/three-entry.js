// What three.lib.js is built from: the parts of three.js that three-view.js uses, and nothing of
// ours. three.lib.js is committed, so the plugin needs no build step; build it again only to take a
// new three.js or when three-view.js needs a class that is not listed here. In an empty folder:
//
//   npm install three@0.187.0 esbuild
//   $env:NODE_PATH = "$PWD\node_modules"     (esbuild looks for `three` from this file's folder otherwise)
//   npx esbuild <repo>/obsidian/huddle-office/dev/three-entry.js --bundle --minify --format=iife `
//     --global-name=HuddleThree "--footer:js=if(typeof module!=='undefined'&&module.exports)module.exports=HuddleThree;" `
//     --outfile=<repo>/obsidian/huddle-office/three.lib.js
//
// three.js is MIT licensed; esbuild keeps its licence comment at the end of the file.
export {
  BoxGeometry, CapsuleGeometry, Color, CylinderGeometry, DirectionalLight, Fog, Group, HemisphereLight,
  Mesh, MeshStandardMaterial, PCFShadowMap, PerspectiveCamera, Raycaster, REVISION, Scene, SphereGeometry,
  TorusGeometry, Vector2, Vector3, WebGLRenderer,
  // For the drawn look of me (three-view.js, meFigure): flat colour, an outline, a turned shape.
  BackSide, LatheGeometry, MeshBasicMaterial,
} from 'three'
export { OrbitControls } from 'three/addons/controls/OrbitControls.js'
