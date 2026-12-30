// Huddle office, the free-camera view (SPEC §3.15): the same office as main.js's Scene, drawn with
// three.js so the camera can turn, zoom and fly into a room. main.js loads this file and
// three.lib.js (three.js itself, built once from dev/three-entry.js) only when this view is chosen;
// the other two views need neither. Hand-written, no build step of its own. It draws what
// readOffice returned and reads nothing itself.
//
// The floor plan is main.js's ROOMS (x and w, 100 px to a unit) in two rows with a corridor between
// them, once for each floor: the two floors take the same place and one is drawn at a time. Only
// the first floor is walked on (the agents never go up; the bosses go by the lift). Every room has a door on the corridor and nobody walks through a wall: routeFrom gives the
// way from any point to a point in a room, through the doors.
'use strict'
;(function () {
  const WALL_H = 0.55
  // The corridor between the two rows is HALL wide either side of its middle line (z = 0): room for
  // two to pass, each on its own side.
  const HALL = 0.8
  const LANE = 0.32
  const ROWS = { top: { z0: -HALL - 3.4, z1: -HALL }, bottom: { z0: HALL, z1: HALL + 2.8 } }
  const RACK = 6        // folders in a row on an agent's rack
  const BOARD_SHOWN = 6 // notes on the board under the clock
  const WALK = 1.6      // units a second

  // ------------------------------------------------------------------------------------------
  // The floor plan (pure: plain numbers, no three.js)

  function layout(rooms) {
    return rooms.map(r => {
      const isTop = r.y < 400
      const row = isTop ? ROWS.top : ROWS.bottom
      const x0 = (r.x - 640) / 100
      const x1 = x0 + r.w / 100
      const o = {
        key: r.key, name: r.name, color: r.color, floor: r.floor || 1, hasAgent: !!r.hasAgent, isSocial: !!r.isSocial, isTop,
        x0, x1, cx: (x0 + x1) / 2, z0: row.z0, z1: row.z1, cz: (row.z0 + row.z1) / 2,
        // Which way somebody at a desk in the room looks: out of its door.
        face: isTop ? 0 : Math.PI,
        doorZ: isTop ? row.z1 : row.z0, farZ: isTop ? row.z0 : row.z1,
      }
      if (o.isSocial) o.kind = 'social'
      else if (o.hasAgent && o.key !== 'office') {
        // An agent's office: the rack of folders along the far wall, the desk to the right of an
        // aisle, the agent behind the desk, the machine by the right wall.
        o.kind = 'rack'
        o.desk = { x: o.cx + 0.3, z: o.z0 + 1.75 }
        o.seat = { x: o.desk.x, z: o.desk.z - 0.42 }
        o.aisle = { x: x0 + 0.55, z: o.z0 + 2.6 }
        o.stand = { x: x0 + 0.55, z: o.z0 + 0.75 }
        o.machine = { x: x1 - 0.3, z: o.z0 + 0.85 }
      } else {
        // A table of folders. The Office Manager's room has its desk on the left of it.
        o.kind = 'table'
        const w = o.key === 'office' ? 2.0 : x1 - x0 - 0.5
        const tz = o.key === 'office' ? o.z0 + 1.8 : isTop ? o.z0 + 1.0 : o.z1 - 1.0
        o.table = { x: o.key === 'office' ? x0 + 2.95 : o.cx, z: tz, w, d: 1.0, step: o.key === 'office' ? 0.74 : 0.5 }
        o.stand = { x: o.table.x, z: tz + (isTop ? 0.85 : -0.85) }
        if (o.hasAgent) {
          // Its door is on the other side than a top room's: the desk is by the door and the
          // agent behind it, looking out. `sidestep` is beside the seat, clear of the desk and of
          // the table: the way from the seat to the door, and back, goes by it.
          o.desk = { x: x0 + 1.0, z: isTop ? o.z0 + 1.6 : o.z0 + 1.0 }
          o.seat = { x: o.desk.x, z: o.desk.z + (isTop ? -0.42 : 0.42) }
          if (!isTop) o.sidestep = { x: o.desk.x + 0.72, z: o.seat.z }
          o.machine = { x: x0 + 0.33, z: o.z1 - 0.5 }
        }
      }
      return o
    })
  }

  // Where the i-th folder of a room lies.
  function slotOf(r, i) {
    if (r.kind === 'rack') return { x: r.x0 + 0.28 + (i % RACK) * 0.28, y: 0.43 + Math.floor(i / RACK) * 0.3, z: r.z0 + 0.25 }
    const t = r.table
    const cols = Math.max(1, Math.floor(t.w / t.step))
    const row = Math.floor(i / cols)
    return { x: t.x - ((cols - 1) * t.step) / 2 + (i % cols) * t.step, y: 0.43 + Math.floor(row / 2) * 0.3, z: t.z - 0.2 + (row % 2) * 0.4 }
  }

  const roomAt = (plan, p) => plan.find(r => p.x >= r.x0 && p.x <= r.x1 && p.z >= r.z0 && p.z <= r.z1) || null
  // The far part of an agent's office, behind the desk: reached by the aisle, not across the desk.
  const isBehindDesk = (r, p) => !!r.aisle && p.z < r.aisle.z - 0.5
  const door = r => ({ x: r.cx, z: r.doorZ })

  // The points to walk through, in order, from p to pos in the room `to`.
  function routeFrom(plan, p, to, pos) {
    const from = roomAt(plan, p)
    const out = r => [{ x: r.aisle.x, z: p.z }, { x: r.aisle.x, z: r.aisle.z }]
    const into = r => [{ x: r.aisle.x, z: r.aisle.z }, { x: r.aisle.x, z: pos.z }]
    if (!to) {
      // A place in the corridor itself: along the middle of it, then to the place.
      const path = []
      if (from) {
        if (isBehindDesk(from, p)) path.push(...out(from))
        path.push(door(from), { x: from.cx, z: 0 })
      } else path.push({ x: p.x, z: 0 })
      path.push({ x: pos.x, z: 0 }, pos)
      return path
    }
    if (from === to) {
      if (isBehindDesk(to, p) === isBehindDesk(to, pos)) return [pos]
      return [...(isBehindDesk(to, p) ? out(to) : into(to)), pos]
    }
    const path = []
    if (from) {
      if (isBehindDesk(from, p)) path.push(...out(from))
      path.push(door(from), { x: from.cx, z: 0 })
    } else path.push({ x: p.x, z: 0 })
    path.push({ x: to.cx, z: 0 }, door(to))
    if (isBehindDesk(to, pos)) path.push(...into(to))
    path.push(pos)
    return path
  }

  // A way as it is walked: along the corridor everybody keeps to one side, the side that depends on
  // which way it goes, so two who meet pass each other. routeFrom and the other ways give the
  // corridor's middle line (z = 0); every stretch along it is moved to its lane here.
  function inLanes(path) {
    const out = path.map(p => ({ ...p }))
    for (let i = 0; i + 1 < path.length; i++) {
      if (path[i].z !== 0 || path[i + 1].z !== 0 || path[i].x === path[i + 1].x) continue
      out[i].z = out[i + 1].z = path[i + 1].x > path[i].x ? LANE : -LANE
    }
    return out
  }

  // Where the two bosses, the bear (熊董) and the duck (鴨總), are downstairs: side by side in the
  // lounge, on the sofa at its far end, turned to the door. `stands` is where the one who greets
  // each stands: before it, on the door's side, facing it; `door` is the
  // lounge's; whoever walks past `mid` in the corridor stops to greet them through the door.
  function bossesOf(plan) {
    const L = plan.find(r => r.key === 'lounge')
    const mid = L.cx
    const bosses = {}
    const stands = {}
    for (const [who, side] of [['bear', -1], ['duck', 1]]) {
      const boss = (bosses[who] = { x: mid + side * 0.35, z: L.farZ - 0.45 })
      const s = { x: boss.x, z: boss.z - 0.9 }
      stands[who] = { ...s, face: Math.atan2(boss.x - s.x, boss.z - s.z) }
    }
    return { mid, bosses, stands, door: { x: L.cx, z: L.doorZ } }
  }

  // ------------------------------------------------------------------------------------------
  // Drawing

  const between = ([a, b]) => a + Math.random() * (b - a)
  const SEAT_ACTS = [{ name: 'stretch', ms: [3000, 4500] }, { name: 'nap', ms: [9000, 16000] }, { name: 'look', ms: [4000, 7000] }]

  class ThreeScene {
    // host: an element to draw into. on: { openItem(id), openAgent(name), leave(is3d) }, all optional.
    // deps: { THREE: three.lib.js's exports, api: main.js's own functions and tables }.
    constructor(host, on, deps) {
      const T = (this.T = deps.THREE)
      this.api = deps.api
      this.host = host
      this.on = on || {}
      this.doc = host.ownerDocument
      this.win = this.doc.defaultView
      this.plan = layout(this.api.ROOMS)
      this.room = Object.fromEntries(this.plan.map(r => [r.key, r]))
      this.walkPlan = this.plan.filter(r => r.floor === 1)
      this.floor = 1
      this.folders = new Map()
      this.agents = new Map()
      this.said = new Map()
      this.labels = []
      this.timers = new Set()
      this.isFirst = true
      this.load = {}
      this.lastWork = {}
      this.breakSpots = [null, null, null]
      this.greetUsers = { bear: null, duck: null }
      this.unread = []
      this.presenting = { bear: null, duck: null }
      this.noteKey = ''
      this.talkUsers = []
      this.picks = []

      host.textContent = ''
      host.classList.add('ho-host', 'ho-three')
      this.overlay = this.el('div', 'ho3-overlay')
      this.clock = this.el('div', 'ho3-clock')
      this.note = this.el('div', 'ho-note')
      // The notes that wait for me: a board under the clock, where nothing of the scene is, on
      // whichever floor is shown.
      this.noteBoard = this.el('div', 'ho3-board ho-note-cards')
      this.watch = this.el('div', 'ho-watch')
      const bar = this.el('div', 'ho3-bar')
      bar.appendChild(this.el('div', 'ho3-title', 'Huddle 辦公室'))
      const button = (text, title, fn) => {
        const b = this.el('button', 'ho3-button', text)
        b.title = title
        b.addEventListener('click', fn)
        bar.appendChild(b)
        return b
      }
      button('平面', '切換成平面圖', () => this.on.leave && this.on.leave(false))
      button('立體', '切換成固定視角的立體圖', () => this.on.leave && this.on.leave(true))
      this.floorButton = button('', '', () => this.setFloor(3 - this.floor))
      bar.appendChild(this.el('span', 'ho3-gap'))
      button('全景', '整間辦公室', () => this.view('all'))
      button('俯視', '從正上方看', () => this.view('top'))
      button('走廊', '站在走廊的一端', () => this.view('corridor'))
      this.inbox = this.el('div', 'ho-inbox')
      bar.appendChild(this.inbox)

      const bg = new T.Color(0x1e1f22)
      try { bg.setStyle(this.win.getComputedStyle(host).backgroundColor) } catch { /* keep the default */ }
      this.bg = bg
      this.renderer = new T.WebGLRenderer({ antialias: true })
      this.renderer.setPixelRatio(Math.min(this.win.devicePixelRatio || 1, 2))
      this.renderer.shadowMap.enabled = true
      this.renderer.shadowMap.type = T.PCFShadowMap
      this.renderer.domElement.className = 'ho3-canvas'
      host.append(this.renderer.domElement, this.overlay, bar, this.clock, this.noteBoard, this.watch, this.note)

      this.scene = new T.Scene()
      this.scene.background = bg
      this.scene.fog = new T.Fog(bg, 20, 38)
      this.camera = new T.PerspectiveCamera(38, 1, 0.1, 100)
      this.controls = new T.OrbitControls(this.camera, this.renderer.domElement)
      Object.assign(this.controls, { enableDamping: true, maxPolarAngle: Math.PI / 2 - 0.08, minDistance: 2.5, maxDistance: 26 })
      this.controls.addEventListener('start', () => { this.hasMoved = true; this.fly = null })
      this.scene.add(new T.HemisphereLight(0xdfe6ff, 0x30323a, 1.15))
      const sun = new T.DirectionalLight(0xfff1dc, 2.1)
      sun.position.set(-5, 10, 6)
      sun.castShadow = true
      sun.shadow.mapSize.set(2048, 2048)
      Object.assign(sun.shadow.camera, { left: -9, right: 9, top: 7, bottom: -7, near: 1, far: 30 })
      sun.shadow.bias = -0.0005
      this.scene.add(sun)

      this.build()
      this.fit()
      this.view('all', 0)
      this.hasMoved = false

      // A click that was not a drag opens what is under it.
      const ray = new T.Raycaster()
      let down = null
      this.onDown = e => { down = [e.clientX, e.clientY] }
      this.onUp = e => {
        if (!down || Math.hypot(e.clientX - down[0], e.clientY - down[1]) > 4) return
        const box = this.renderer.domElement.getBoundingClientRect()
        ray.setFromCamera(new T.Vector2(((e.clientX - box.left) / box.width) * 2 - 1, 1 - ((e.clientY - box.top) / box.height) * 2), this.camera)
        const hit = ray.intersectObjects(this.picks.filter(o => o.parent && this.isShown(o)), true)[0]
        for (let o = hit && hit.object; o; o = o.parent) if (o.userData.onClick) return o.userData.onClick()
      }
      this.renderer.domElement.addEventListener('pointerdown', this.onDown)
      this.renderer.domElement.addEventListener('pointerup', this.onUp)

      this.idleTimer = setInterval(() => this.idleTick(), 2500)
      this.last = this.win.performance.now()
      this.t = 0
      const frame = () => {
        this.raf = this.win.requestAnimationFrame(frame)
        // Nothing is drawn while the view is out of sight.
        if (!host.isConnected || host.offsetParent === null) return
        const now = this.win.performance.now()
        const dt = Math.min((now - this.last) / 1000, 0.05)
        this.last = now
        this.t += dt
        this.step(dt)
      }
      frame()
    }

    el(tag, cls, text) {
      const n = this.doc.createElement(tag)
      if (cls) n.className = cls
      if (text != null) n.textContent = text
      return n
    }

    later(ms, fn) {
      const t = setTimeout(() => { this.timers.delete(t); fn() }, ms)
      this.timers.add(t)
    }

    mat(color, extra) { return new this.T.MeshStandardMaterial({ color, roughness: 0.85, ...extra }) }

    box(w, h, d, material, x, y, z, parent) {
      const m = new this.T.Mesh(new this.T.BoxGeometry(w, h, d), material)
      m.position.set(x, y, z)
      m.castShadow = m.receiveShadow = true
      ;(parent || this.into || this.scene).add(m)
      return m
    }

    // A piece of text that follows a point of the scene: an object, or a fixed place. `below` hangs
    // it under the point instead of standing it on it.
    label(cls, at, lift, below) {
      const l = { el: this.el('div', `ho3-label ${cls}`), obj: at.isObject3D ? at : null, pos: at.isObject3D ? null : at, lift: lift || 0, below: !!below, floor: this.into && this.into === this.floors[2] ? 2 : 1 }
      this.overlay.appendChild(l.el)
      this.labels.push(l)
      return l
    }

    unlabel(l) {
      l.el.remove()
      const i = this.labels.indexOf(l)
      if (i >= 0) this.labels.splice(i, 1)
    }

    v(p, y) { return new this.T.Vector3(p.x, y || 0, p.z) }

    isShown(o) {
      for (; o; o = o.parent) if (!o.visible) return false
      return true
    }

    // Shows one floor. Each floor is a group of its own; what build() makes goes into `this.into`.
    setFloor(floor) {
      this.floor = floor === 2 ? 2 : 1
      for (const f of [1, 2]) this.floors[f].visible = f === this.floor
      const { FLOOR_NAME } = this.api
      const waiting = this.floor === 1 && this.unread && this.unread.length ? ` · 留言 ${this.unread.length}` : ''
      this.floorButton.textContent = FLOOR_NAME[3 - this.floor] + waiting
      this.floorButton.title = `現在是 ${FLOOR_NAME[this.floor]}，切換到 ${FLOOR_NAME[3 - this.floor]}`
    }

    build() {
      const T = this.T
      const mix = (a, t) => new T.Color(a).lerp(this.bg, t)
      const dark = this.mat(0x3b3d44)
      this.floors = { 1: new T.Group(), 2: new T.Group() }
      this.scene.add(this.floors[1], this.floors[2])
      this.into = null
      // The slab and the corridor are the same on both floors.
      this.box(14.2, 0.1, 9.2, this.mat(mix(0x8a8f98, 0.8)), 0, -0.06, -0.3).castShadow = false
      this.box(12.9, 0.02, HALL * 2 - 0.1, this.mat(mix(0x8a8f98, 0.66)), 0, 0, 0).castShadow = false
      const wood = this.mat(0x5a4a3a)
      for (const r of this.plan) {
        this.into = this.floors[r.floor]
        const w = r.x1 - r.x0
        const d = r.z1 - r.z0
        this.box(w, 0.04, d, this.mat(mix(r.color, 0.72)), r.cx, 0.01, r.cz).castShadow = false
        const wall = this.mat(mix(r.color, 0.45))
        const side = (w - 0.7) / 2   // the door is a 0.7 gap in the wall on the corridor
        for (const [x, z, ww, dd] of [[r.cx, r.farZ, w, 0.05], [r.x0, r.cz, 0.05, d], [r.x1, r.cz, 0.05, d], [r.x0 + side / 2, r.doorZ, side, 0.05], [r.x1 - side / 2, r.doorZ, side, 0.05]]) {
          this.box(ww, WALL_H, dd, wall, x, WALL_H / 2, z)
        }
        this.box(w, 0.03, 0.06, this.mat(r.color, { emissive: r.color, emissiveIntensity: 0.35 }), r.cx, WALL_H + 0.015, r.farZ)
        // Over the far wall; higher in the top row, where the folders on the rack have their numbers.
        r.label = this.label('ho3-room', this.v({ x: r.cx, z: r.farZ }, r.isTop ? 1.2 : WALL_H + 0.22))
        r.label.el.style.borderColor = r.color
        r.label.el.textContent = r.name
        r.label.el.addEventListener('click', () => this.flyTo(r))
        if (r.kind === 'rack') this.box(RACK * 0.28 + 0.06, 0.42, 0.34, wood, r.x0 + 0.28 + ((RACK - 1) * 0.28) / 2, 0.21, r.z0 + 0.25)
        if (r.kind === 'table') this.box(r.table.w, 0.42, r.table.d, wood, r.table.x, 0.21, r.table.z)
        if (!r.hasAgent) continue
        // Desk, monitor (seen from behind: the agent faces the camera's side), and the agent.
        this.box(0.95, 0.05, 0.45, this.mat(0x8a6b4c), r.desk.x, 0.42, r.desk.z)
        for (const s of [-0.42, 0.42]) this.box(0.05, 0.42, 0.4, dark, r.desk.x + s, 0.21, r.desk.z)
        // The screen is at the edge of the desk away from the agent.
        const sz = r.desk.z + (r.face ? -0.12 : 0.12)
        this.box(0.05, 0.08, 0.05, dark, r.desk.x, 0.47, sz)
        const screen = this.box(0.44, 0.29, 0.04, this.mat(0x15161a, { emissive: r.color, emissiveIntensity: 0 }), r.desk.x, 0.63, sz)
        this.agents.set(r.key, this.buildAgent(r, screen))
      }
      // The lift, on both floors: a cabin against the far wall, its doors to the room.
      for (const r of [this.room.lift, this.room.lift2]) {
        this.into = this.floors[r.floor]
        const s = r.isTop ? 1 : -1
        this.box(1.0, 0.95, 0.5, dark, r.cx, 0.475, r.farZ + s * 0.3)
        for (const i of [-1, 1]) this.box(0.36, 0.78, 0.03, this.mat(0xaeb6c2, { metalness: 0.5, roughness: 0.4 }), r.cx + i * 0.19, 0.39, r.farZ + s * 0.565)
        this.box(0.3, 0.06, 0.03, this.mat(0x2fbf71, { emissive: 0x2fbf71, emissiveIntensity: 0.8 }), r.cx, 0.87, r.farZ + s * 0.565)
      }
      this.liftAt = { x: this.room.lift.cx, z: this.room.lift.cz }
      this.into = this.floors[1]
      // The lounge, where the bosses sit downstairs: a rug, and the sofa along the far wall they sit on.
      // The break room: a counter, a water cooler, a plant, and room for two to talk.
      const L = this.room.lounge
      const sofa = this.mat(mix(L.color, 0.3))
      this.box(1.5, 0.26, 0.4, sofa, L.cx, 0.13, L.z1 - 0.45)
      this.box(1.5, 0.5, 0.12, sofa, L.cx, 0.25, L.z1 - 0.2)
      const rug = new T.Mesh(new T.CylinderGeometry(0.95, 0.95, 0.02, 32), this.mat(mix(L.color, 0.5)))
      rug.position.set(L.cx, 0.04, L.z0 + 1.4)
      rug.receiveShadow = true
      this.floors[1].add(rug)
      const B = this.room.break
      // Two who talk stand face to face left of the way in, clear of those who go for a drink.
      this.talkSpots = [-1, 1].map(s => ({ x: B.cx - 0.95 + s * 0.35, z: B.z0 + 0.75, face: (-s * Math.PI) / 2 }))
      this.box(2.2, 0.5, 0.4, this.mat(0x6b5a44), B.cx, 0.25, B.z1 - 0.3)
      this.box(2.2, 0.03, 0.44, this.mat(0xd8d2c4), B.cx, 0.515, B.z1 - 0.3)
      this.box(0.3, 0.6, 0.3, this.mat(0xe8eaee), B.x1 - 0.4, 0.3, B.z0 + 0.5)
      const jug = new T.Mesh(new T.CylinderGeometry(0.12, 0.12, 0.3, 20), this.mat(0x6fc3ff, { transparent: true, opacity: 0.75 }))
      jug.position.set(B.x1 - 0.4, 0.75, B.z0 + 0.5)
      this.box(0.22, 0.2, 0.22, this.mat(0x7a4d32), B.x0 + 0.4, 0.1, B.z0 + 0.45)
      const leaf = new T.Mesh(new T.SphereGeometry(0.24, 12, 10), this.mat(0x3f8f4f))
      leaf.position.set(B.x0 + 0.4, 0.48, B.z0 + 0.45)
      leaf.castShadow = true
      this.floors[1].add(jug, leaf)
      this.breakAt = i => ({ x: B.cx - 0.7 + i * 0.7, z: B.z1 - 0.8 })
      // The bosses, each looking down the corridor's width. Each has a
      // stand on both floors (in the corridor downstairs, in its office upstairs) and is on one.
      this.boss = bossesOf(this.walkPlan)
      this.bossHomes = { 1: this.boss.bosses, 2: { bear: { x: this.room.bearRoom.cx, z: this.room.bearRoom.cz }, duck: { x: this.room.duckRoom.cx, z: this.room.duckRoom.cz } } }
      this.bossFigs = {}
      // What a boss is made of in this view: spheres [radius, colour, x, y, z, sx, sy, sz, turn]. A plain
      // figure in the colour of its office, unless characters.js gives its own (main.js's CHARACTERS).
      const own = this.api.CHARACTERS || {}
      const plain = color => () => [[0.24, color, 0, 0.26, 0, 1, 1.05, 0.9], [0.2, 0xf1c9a5, 0, 0.64, 0]]
      const parts = who => (own[who] && own[who].parts) || plain(who === 'bear' ? 0xc9a227 : 0xffd41d)
      for (const who of ['bear', 'duck']) {
        this.buildBossOffice(who)
        const floor = this.api.bossAt[who].floor
        const at = this.bossHomes[floor][who]
        const k = new T.Group()
        k.position.set(at.x, 0, at.z)
        k.scale.setScalar(0.65)
        // Turned first, then leant: a nod goes the way it faces.
        k.rotation.order = 'YXZ'
        for (const [rad, color, x, y, z, sx = 1, sy = 1, sz = 1, rz = 0] of parts(who)([-1, 1])) {
          const m = new T.Mesh(new T.SphereGeometry(rad, 18, 14), this.mat(color))
          m.position.set(x, y, z)
          m.scale.set(sx, sy, sz)
          m.rotation.z = rz
          m.castShadow = true
          k.add(m)
        }
        this.floors[floor].add(k)
        const label = this.label('ho3-note', k, 0.68)
        label.el.textContent = this.api.BOSS[who].name
        label.floor = floor
        this.bossFigs[who] = { who, g: k, label, bubble: this.label('ho-bubble ho3-bubble', k, 0.86), path: [], then: null, face: 0, isMoving: false, replyUntil: 0, replyTo: null }
        // Downstairs it stands in the lounge and looks out of its door.
        k.rotation.y = floor === 1 ? Math.PI : 0
      }
      // The meeting room: five chairs at its table (three on the far side, two on the door's).
      const M = this.room.meeting
      this.into = this.floors[M ? M.floor : 2]
      if (M) {
        const seat = this.mat(0x5b616b)
        this.teamSeats = [[-0.48, 1], [0, 1], [0.48, 1], [-0.3, -1], [0.3, -1]].map(([dx, side]) => ({ x: M.table.x + dx, z: M.table.z + side * 0.72, face: side > 0 ? Math.PI : 0 }))
        for (const s of this.teamSeats) {
          this.box(0.3, 0.04, 0.3, seat, s.x, 0.24, s.z)
          this.box(0.3, 0.36, 0.04, seat, s.x, 0.42, s.z + (s.face ? 0.15 : -0.15))
        }
      }
      this.teamFigures = []
      this.teamKey = null
      // The council's office: a desk for every role of the roster, and the role behind it, looking
      // out of the door.
      const C = this.room.council
      this.councilFigs = {}
      Object.entries(this.api.TEAM_ROLE).forEach(([role, info], i, all) => {
        const x = C.x0 + ((C.x1 - C.x0) * (i + 0.5)) / all.length
        const z = C.z0 + 1.7
        this.box(0.95, 0.05, 0.45, this.mat(0x8a6b4c), x, 0.42, z)
        for (const side of [-0.42, 0.42]) this.box(0.05, 0.42, 0.4, dark, x + side, 0.21, z)
        // Its computer: lit in the role's colour while the role is at the desk.
        this.box(0.05, 0.08, 0.05, dark, x, 0.47, z - 0.12)
        const screen = this.box(0.44, 0.29, 0.04, this.mat(0x15161a, { emissive: info.color, emissiveIntensity: 0.6 }), x, 0.63, z - 0.12)
        const g = this.teamFigure(info.color)
        // Behind its desk, looking out of the door.
        const home = { x, z: z + 0.42 }
        g.position.set(home.x, 0, home.z)
        g.rotation.y = C.face
        g.userData.onClick = () => this.on.openItem && this.on.openItem(`team/roles/${role}`)
        this.floors[2].add(g)
        this.picks.push(g)
        const tag = this.label('ho3-note', g, 1.02)
        tag.el.textContent = info.name
        this.councilFigs[role] = { g, home, screen, path: [], face: 0, seat: null, info, tag, isBusy: false }
      })
      // My cubicle: a desk with my computer, and me behind it; under it, what waits for me.
      const my = this.room.myRoom
      // (its screen stands at one end of the desk, clear of me)
      this.into = this.floors[2]
      const mz = my.z0 + 1.75
      const { ME } = this.api
      this.box(0.95, 0.05, 0.45, this.mat(0x8a6b4c), my.cx, 0.42, mz)
      for (const side of [-0.42, 0.42]) this.box(0.05, 0.42, 0.4, dark, my.cx + side, 0.21, mz)
      this.box(0.05, 0.08, 0.05, dark, my.cx - 0.32, 0.47, mz + 0.1)
      this.box(0.3, 0.22, 0.04, this.mat(0x15161a, { emissive: ME.color, emissiveIntensity: 0.6 }), my.cx - 0.32, 0.6, mz + 0.1)
      // Me, on a stool behind the desk.
      this.box(0.4, 0.2, 0.3, dark, my.cx + 0.1, 0.1, mz - 0.5)
      const me = this.meFigure()
      me.position.set(my.cx + 0.1, 0.2, mz - 0.5)
      this.floors[2].add(me)
      this.label('ho3-note', me, 1.0).el.textContent = ME.name
      this.meCaption = this.label('ho3-caption', this.v({ x: my.cx, z: mz + 0.55 }, 0.05), 0, true)
      // Where whoever brings a note stands: before my desk and turned to me.
      this.noteSpots = { bear: { x: my.cx - 0.4, z: mz + 0.8 }, duck: { x: my.cx + 0.4, z: mz + 0.8 } }
      this.into = null
      this.setFloor(this.floor)
    }

    // ---- the bosses and the lift (the rules of Scene: bossTick, rideBoss)

    bossHere(who) { return this.api.bossAt[who].floor === 1 && !this.bossFigs[who].isMoving }

    // From a boss's place on a floor to the lift: out to the corridor, along it, into the lift's room.
    bossWay(who, floor) {
      const home = this.bossHomes[floor][who]
      // Upstairs it stands behind its desk: round the desk first, then out by the door.
      const doorZ = this.room.bearRoom.doorZ
      const round = floor === 2 ? [{ x: home.x + 1.15, z: home.z }, { x: home.x + 1.15, z: doorZ - 0.5 }, { x: home.x, z: doorZ }] : []
      // Downstairs it is in the lounge: out by the lounge's door.
      const out = floor === 2 ? { x: home.x, z: 0 } : { x: this.boss.door.x, z: 0 }
      return [home, ...round, ...(floor === 2 ? [] : [this.boss.door]), out, { x: this.liftAt.x, z: 0 }, this.liftAt]
    }

    bossTick(now) {
      const { api } = this
      const isSanLow = [...this.agents.keys()].some(key => api.sanOf(key) <= api.SAN.low)
      for (const who of Object.keys(this.bossFigs)) {
        const at = api.bossAt[who]
        if (this.bossFigs[who].isMoving || this.greetUsers[who] || this.presenting[who]) continue
        if (!at.nextAt) at.nextAt = now + between(api.BOSS_STAY_MS)
        const to = api.bossFloorWanted(who, at.floor, { isTeamLive: !!this.isTeamLive, isSanLow, isDue: now >= at.nextAt })
        if (to !== at.floor) this.rideBoss(who, to)
      }
    }

    // To the lift, out of sight while it rides, then from the lift to its stand on the other floor.
    rideBoss(who, to) {
      const fig = this.bossFigs[who]
      const at = this.api.bossAt[who]
      fig.isMoving = true
      at.nextAt = Date.now() + 15000 + between(this.api.BOSS_STAY_MS)
      fig.path = inLanes(this.bossWay(who, at.floor).slice(1))
      fig.then = () => {
        fig.g.visible = false
        fig.label.floor = 0
        this.later(500, () => {
          at.floor = to
          this.floors[to].add(fig.g)
          fig.label.floor = to
          fig.g.visible = true
          fig.path = inLanes(this.bossWay(who, to).reverse().slice(1))
          fig.then = () => { fig.isMoving = false }
        })
      }
    }

    stepBoss(fig, t, dt) {
      const p = fig.g.position
      if (fig.path.length) {
        const to = fig.path[0]
        const dx = to.x - p.x
        const dz = to.z - p.z
        const left = Math.hypot(dx, dz)
        const go = 1.3 * dt
        if (left <= go) {
          p.x = to.x
          p.z = to.z
          fig.path.shift()
          if (!fig.path.length && fig.then) {
            const then = fig.then
            fig.then = null
            then()
          }
        } else {
          p.x += (dx / left) * go
          p.z += (dz / left) * go
          fig.face = Math.atan2(dx, dz)
        }
      } else if (fig.replyUntil > t && fig.replyTo) {
        // It turns to whoever greets it.
        fig.face = Math.atan2(fig.replyTo.x - p.x, fig.replyTo.z - p.z)
      } else {
        // Inside a room it looks out of the door: the lounge's is behind it as the plan is drawn.
        // Before my desk with a note it faces me.
        fig.face = this.api.bossAt[fig.who].floor === 1 || this.presenting[fig.who] === 'there' ? Math.PI : 0
      }
      // It hops along as it walks.
      const isReplying = fig.replyUntil > t && !fig.path.length
      // Downstairs, when it is there, it sits on the sofa.
      const seat = !fig.isMoving && this.api.bossAt[fig.who].floor === 1 ? 0.26 : 0
      const y = fig.path.length ? Math.abs(Math.sin(t * 9)) * 0.06 : seat + (isReplying ? Math.abs(Math.sin(t * 7)) * 0.03 : 0)
      // A nod to whoever greeted it.
      const nod = isReplying ? 0.22 * Math.max(0, Math.sin(t * 7)) : 0
      fig.g.rotation.x += (nod - fig.g.rotation.x) * Math.min(1, dt * 10)
      p.y += (y - p.y) * Math.min(1, dt * 10)
      const turn = Math.atan2(Math.sin(fig.face - fig.g.rotation.y), Math.cos(fig.face - fig.g.rotation.y))
      fig.g.rotation.y += turn * Math.min(1, dt * 8)
    }

    // A boss's office upstairs: a rug, its chair and the desk it stands behind (a screen and a
    // name plate on it), a shelf of books on the far wall, a sofa for visitors, a
    // plant, and things of its own: the bear's trophy, fridge and snacks, the duck's pond.
    buildBossOffice(who) {
      const T = this.T
      const R = this.room[who === 'bear' ? 'bearRoom' : 'duckRoom']
      const at = this.bossHomes[2][who]
      const accent = who === 'bear' ? 0xe5484d : 0xf4511e
      const wood = this.mat(who === 'bear' ? 0x4a2f22 : 0x7a5a36)
      const dark = this.mat(0x3b3d44)
      const add = m => { m.castShadow = m.receiveShadow = true; this.floors[2].add(m); return m }
      const round = (rTop, rBottom, h, material, x, y, z) => { const m = add(new T.Mesh(new T.CylinderGeometry(rTop, rBottom, h, 28), material)); m.position.set(x, y, z); return m }
      this.into = this.floors[2]
      round(1.25, 1.25, 0.02, this.mat(new T.Color(accent).lerp(this.bg, 0.55)), at.x, 0.04, at.z + 0.25).castShadow = false
      // Its chair, behind where it stands.
      this.box(0.56, 0.08, 0.42, this.mat(accent), at.x, 0.3, at.z - 0.44)
      this.box(0.56, 0.7, 0.08, this.mat(accent), at.x, 0.55, at.z - 0.66)
      this.box(0.08, 0.3, 0.08, dark, at.x, 0.15, at.z - 0.44)
      // The desk, between the boss and the door.
      const dz = at.z + 0.75
      this.box(1.5, 0.06, 0.6, wood, at.x, 0.5, dz)
      this.box(1.4, 0.46, 0.04, wood, at.x, 0.24, dz + 0.26)
      for (const s of [-0.7, 0.7]) this.box(0.05, 0.47, 0.56, wood, at.x + s, 0.235, dz)
      this.box(0.05, 0.08, 0.05, dark, at.x - 0.4, 0.57, dz)
      this.box(0.44, 0.29, 0.04, this.mat(0x15161a, { emissive: accent, emissiveIntensity: 0.5 }), at.x - 0.4, 0.73, dz)
      this.box(0.34, 0.09, 0.04, this.mat(0xffffff), at.x + 0.35, 0.575, dz + 0.22)
      // The shelf on the far wall, left of the middle.
      const sx = R.x0 + 1.3
      this.box(1.7, 0.9, 0.28, this.mat(0x5a4a3a), sx, 0.45, R.z0 + 0.2)
      const books = [0x56b4e9, 0xe69f00, 0x2fbf71, 0xe5484d, 0xb07cf7, 0xd0d4da, 0xf0e442]
      for (let row = 0; row < 2; row++) books.forEach((c, i) => this.box(0.16, 0.26, 0.05, this.mat(c), sx - 0.66 + i * 0.22, 0.3 + row * 0.38, R.z0 + 0.35))
      // Visitors sit by the right wall.
      const sofa = this.mat(new T.Color(R.color).lerp(this.bg, 0.3))
      this.box(0.45, 0.26, 1.3, sofa, R.x1 - 0.85, 0.13, at.z + 0.2)
      this.box(0.12, 0.5, 1.3, sofa, R.x1 - 0.58, 0.25, at.z + 0.2)
      this.box(0.22, 0.2, 0.22, this.mat(0x7a4d32), R.x1 - 0.4, 0.1, R.z0 + 0.45)
      const leaf = add(new T.Mesh(new T.SphereGeometry(0.24, 12, 10), this.mat(0x3f8f4f)))
      leaf.position.set(R.x1 - 0.4, 0.48, R.z0 + 0.45)
      const px = R.x0 + 0.95
      const pz = at.z + 0.75
      if (who === 'bear') {
        const gold = this.mat(0xf2c94c, { metalness: 0.6, roughness: 0.35 })
        this.box(0.34, 0.5, 0.34, dark, px, 0.25, pz)
        round(0.05, 0.1, 0.06, gold, px, 0.53, pz)
        round(0.13, 0.05, 0.2, gold, px, 0.66, pz)
        // A fridge and a cabinet of snacks on the far wall, right of the shelf.
        const fx = R.x0 + 3.2
        const fz = R.z0 + 0.32
        this.box(0.5, 1.0, 0.5, this.mat(0xe8eaee, { roughness: 0.4 }), fx, 0.5, fz)
        this.box(0.5, 0.015, 0.02, dark, fx, 0.66, fz + 0.255)
        for (const y of [0.82, 0.42]) this.box(0.03, 0.2, 0.03, this.mat(0x8a8f98, { metalness: 0.6, roughness: 0.4 }), fx + 0.18, y, fz + 0.265)
        const cx = R.x0 + 4.0
        this.box(0.7, 0.8, 0.34, this.mat(0x8a6b4c), cx, 0.4, R.z0 + 0.24)
        const snacks = [0xe5484d, 0xf2c94c, 0x2fbf71, 0x56b4e9, 0xe69f00]
        for (let row = 0; row < 3; row++) {
          this.box(0.62, 0.02, 0.06, this.mat(0xf6efd9), cx, 0.13 + row * 0.25, R.z0 + 0.42)
          snacks.forEach((c, i) => this.box(0.09, 0.14, 0.05, this.mat(snacks[(i + row) % snacks.length]), cx - 0.24 + i * 0.12, 0.21 + row * 0.25, R.z0 + 0.42))
        }
      } else {
        round(0.7, 0.7, 0.06, this.mat(0x8a8f98), px, 0.03, pz)
        round(0.62, 0.62, 0.07, this.mat(0x3a8fd0, { transparent: true, opacity: 0.85, roughness: 0.2 }), px, 0.035, pz).castShadow = false
        const toy = add(new T.Mesh(new T.SphereGeometry(0.07, 12, 10), this.mat(0xffd41d)))
        toy.position.set(px + 0.25, 0.11, pz - 0.15)
      }
    }

    // Me: the figure characters.js gives (main.js's CHARACTERS), or a plain one in my colour.
    meFigure() {
      const own = this.api.CHARACTERS && this.api.CHARACTERS.me
      if (own && own.figure) return own.figure(this.T)
      return this.teamFigure(parseInt(String(this.api.ME.color).slice(1), 16))
    }

    // A small figure of the council: a body in the role's colour, a head, hair.
    teamFigure(color) {
      const T = this.T
      const g = new T.Group()
      const body = new T.Mesh(new T.CapsuleGeometry(0.13, 0.2, 6, 12), this.mat(color))
      body.position.y = 0.5
      const head = new T.Mesh(new T.SphereGeometry(0.12, 18, 14), this.mat(0xf1c9a5))
      head.position.y = 0.84
      const hair = new T.Mesh(new T.SphereGeometry(0.127, 18, 10, 0, Math.PI * 2, 0, Math.PI * 0.45), this.mat(0x2b2320))
      hair.position.y = 0.85
      for (const m of [body, head, hair]) m.castShadow = true
      g.add(body, head, hair)
      return g
    }

    // The way of a council figure from where it is to a place in the council's office or in the
    // meeting room: out of the room it is in by its door, along the corridor, in by the other door.
    councilWay(fig, toRoom, pos) {
      const C = this.room.council
      const p = fig.g.position
      const inside = r => p.x >= r.x0 && p.x <= r.x1 && p.z >= r.z0
      const from = [C, this.room.meeting].find(inside)
      if (from === toRoom) return [pos]
      const lane = r => (r === C ? [{ x: r.cx, z: r.z0 + 0.9 }] : [])
      // A seat of the council's office is behind its desk: left and reached by the gap beside the desk.
      const by = q => [{ x: q.x + 0.6, z: q.z }, { x: q.x + 0.6, z: C.z0 + 0.9 }]
      const out = from ? [...(from === C ? (p.z > C.z0 + 1.3 ? by(p) : [{ x: p.x, z: C.z0 + 0.9 }]) : []), ...lane(from), { x: from.cx, z: 0 }] : [{ x: p.x, z: 0 }]
      return inLanes([...out, { x: toRoom.cx, z: 0 }, ...lane(toRoom), ...(toRoom === C ? by(pos).reverse() : []), pos])
    }

    // Seats the agent team at work now at the meeting table (see Scene.seatTeam of main.js): a
    // teammate whose role is one of the roster's walks over from its desk in the council's office,
    // anybody else is put on a chair for the time being. With no team at work the table is empty.
    seatTeam(latest, team) {
      if (!this.teamSeats) return
      const { api } = this
      const { table: seats, desks } = api.teamPlaces(team)
      // A role that works at its desk stays there: its screen and its line say what it does.
      for (const [role, fig] of Object.entries(this.councilFigs)) {
        if (!fig.info.atDesk) continue
        const mine = desks[role] || []
        const busy = mine.find(m => m.status !== 'idle')
        fig.isBusy = !!busy
        const text = busy ? `${fig.info.name} · ${busy.action || '工作中'}` : mine.length ? `${fig.info.name} · 等訊息` : fig.info.name
        if (fig.tag.el.textContent !== text) fig.tag.el.textContent = text
        fig.tag.el.title = mine.map(api.teammateLine).join('\n')
      }
      const key = `${team ? `live|${team.id}` : ''}|${seats.map(s => `${s.name}:${s.role}`).join(',')}`
      if (key === this.teamKey) return
      this.teamKey = key
      for (const g of this.teamFigures) {
        this.floors[2].remove(g)
        g.traverse(o => { if (o.geometry) o.geometry.dispose(); if (o.material) o.material.dispose() })
      }
      this.teamFigures = []
      const taken = new Set()
      api.seatsOf(seats.length).forEach((at, i) => {
        const s = seats[i]
        const p = this.teamSeats[at]
        const own = this.councilFigs[s.role]
        if (own && !taken.has(own)) {
          taken.add(own)
          if (own.seat !== p) {
            own.seat = p
            own.path = inLanes(this.councilWay(own, this.room.meeting, p))
          }
          return
        }
        const g = this.teamFigure((api.TEAM_ROLE[s.role] || api.TEAM_OTHER).color)
        g.position.set(p.x, 0, p.z)
        g.rotation.y = p.face
        if (api.TEAM_ROLE[s.role]) g.userData.onClick = () => this.on.openItem && this.on.openItem(`team/roles/${s.role}`)
        this.floors[2].add(g)
        this.picks.push(g)
        this.teamFigures.push(g)
      })
      // Whoever is not in the team any more goes back to its desk.
      for (const fig of Object.values(this.councilFigs)) {
        if (taken.has(fig) || !fig.seat) continue
        fig.seat = null
        fig.path = inLanes(this.councilWay(fig, this.room.council, fig.home))
      }
    }

    stepCouncil(fig, t, dt) {
      const p = fig.g.position
      if (fig.path.length) {
        const to = fig.path[0]
        const dx = to.x - p.x
        const dz = to.z - p.z
        const left = Math.hypot(dx, dz)
        const go = WALK * dt
        if (left <= go) {
          p.x = to.x
          p.z = to.z
          fig.path.shift()
        } else {
          p.x += (dx / left) * go
          p.z += (dz / left) * go
          fig.face = Math.atan2(dx, dz)
        }
      } else fig.face = fig.seat ? fig.seat.face : this.room.council.face
      // At work at its desk it rocks a little over its keys, and its screen is brighter.
      p.y = fig.path.length ? Math.abs(Math.sin(t * 11)) * 0.02 : fig.isBusy ? Math.abs(Math.sin(t * 9)) * 0.012 : 0
      fig.screen.material.emissiveIntensity = !fig.seat && !fig.path.length ? (fig.isBusy ? 1.1 + Math.sin(t * 14 + fig.g.id) * 0.25 : 0.6 + Math.sin(t * 5 + fig.g.id) * 0.1) : 0.04
      const turn = Math.atan2(Math.sin(fig.face - fig.g.rotation.y), Math.cos(fig.face - fig.g.rotation.y))
      fig.g.rotation.y += turn * Math.min(1, dt * 10)
    }

    buildAgent(r, screen) {
      const T = this.T
      const limb = (len, rad, material) => {
        const g = new T.CapsuleGeometry(rad, len, 4, 8)
        g.translate(0, -len / 2, 0)
        const m = new T.Mesh(g, material)
        m.castShadow = true
        return m
      }
      const g = new T.Group()
      const shirt = this.mat(r.color)
      const body = new T.Mesh(new T.CapsuleGeometry(0.15, 0.22, 6, 12), shirt)
      body.position.y = 0.5
      body.castShadow = true
      const head = new T.Group()
      head.position.y = 0.87
      const skull = new T.Mesh(new T.SphereGeometry(0.14, 18, 14), this.mat(0xf1c9a5))
      skull.castShadow = true
      const hair = new T.Mesh(new T.SphereGeometry(0.147, 18, 10, 0, Math.PI * 2, 0, Math.PI * 0.45), this.mat(0x2b2320))
      hair.position.y = 0.01
      head.add(skull, hair)
      for (const x of [-0.05, 0.05]) {
        const eye = new T.Mesh(new T.SphereGeometry(0.018, 8, 8), this.mat(0x1a1a1a))
        eye.position.set(x, 0.01, 0.13)
        head.add(eye)
      }
      const arms = [-1, 1].map(s => { const a = limb(0.2, 0.045, shirt); a.position.set(s * 0.19, 0.66, 0); return a })
      const legs = [-1, 1].map(s => { const l = limb(0.2, 0.055, this.mat(0x2d3340)); l.position.set(s * 0.07, 0.3, 0); return l })
      g.add(body, head, ...arms, ...legs)
      g.position.set(r.seat.x, 0, r.seat.z)
      g.rotation.y = r.face
      // Turned first, then leant.
      g.rotation.order = 'YXZ'
      const name = this.api.AGENT_NAME[r.key]
      g.userData.onClick = () => this.on.openAgent && this.on.openAgent(name)
      this.floors[1].add(g)
      this.picks.push(g)

      // The machine: a cabinet with a turning ring and a bar, there while a command runs in the background.
      const m = new T.Group()
      m.position.set(r.machine.x, 0, r.machine.z)
      this.box(0.4, 0.7, 0.4, this.mat(0x444852, { metalness: 0.4, roughness: 0.5 }), 0, 0.35, 0, m)
      const ring = new T.Mesh(new T.TorusGeometry(0.12, 0.028, 10, 28), this.mat(0x9fe8ff, { emissive: 0x9fe8ff, emissiveIntensity: 0.9 }))
      ring.position.set(0, 0.47, 0.21)
      this.box(0.3, 0.05, 0.02, this.mat(0x15171a), 0, 0.2, 0.21, m)
      const fill = this.box(0.3, 0.05, 0.03, this.mat(0x2fbf71, { emissive: 0x2fbf71, emissiveIntensity: 0.8 }), 0, 0.2, 0.212, m)
      m.add(ring)
      m.visible = false
      this.floors[1].add(m)

      const c = {
        key: r.key, room: r, g, body, head, arms, legs, screen, posture: 'idle', isDebugging: false,
        queue: [], path: [], leg: null, carrying: null, activity: null, token: 0, face: 0, nextIdleAt: 0, meetingUntil: 0, passUntil: 0,
        san: this.label('ho3-san', g, 1.02), sanShown: null,
        machine: { g: m, ring, fill, part: null, label: this.label('ho3-note', m, 0.78) },
        caption: this.label('ho3-caption', this.v({ x: r.desk.x, z: r.desk.z + (r.face ? -0.55 : 0.55) }, 0.05), 0, true),
        bubble: this.label('ho-bubble ho3-bubble', g, 1.2),
      }
      c.caption.el.addEventListener('click', g.userData.onClick)
      return c
    }

    // ---- camera

    view(name, secs = 0.9) {
      const T = this.T
      // A narrow pane needs the camera further back to hold the whole floor.
      const k = Math.max(1, 1.75 / (this.camera.aspect || 1.75))
      const to = {
        all: [new T.Vector3(0, 9.2 * k, 10.4 * k), new T.Vector3(0, 0, -0.1)],
        top: [new T.Vector3(0, 15.5 * k, 0.6), new T.Vector3(0, 0, -0.2)],
        corridor: [new T.Vector3(-7.6, 1.5, 0), new T.Vector3(0, 0.5, 0)],
      }[name]
      this.flyCamera(to[0], to[1], secs)
    }

    flyTo(r) { this.flyCamera(new this.T.Vector3(r.cx, 3.1, r.cz + 4.2), new this.T.Vector3(r.cx, 0.4, r.cz), 0.9) }

    flyCamera(pos, target, secs) {
      if (!secs) {
        this.camera.position.copy(pos)
        this.controls.target.copy(target)
        return
      }
      this.fly = { p0: this.camera.position.clone(), t0: this.controls.target.clone(), p1: pos, t1: target, at: this.t, secs }
    }

    fit() {
      const w = this.host.clientWidth || 1280
      const h = this.host.clientHeight || 720
      this.renderer.setSize(w, h)
      this.camera.aspect = w / h
      this.camera.updateProjectionMatrix()
      if (!this.hasMoved && !this.fly) this.view('all', 0)
    }

    // ---- what the office says (the same reading as Scene.update)

    update(model, nowMs = Date.now()) {
      const { api } = this
      this.note.textContent = model.error || (model.items.some(it => !it.isSession) ? '' : '目前沒有進行中的案件')
      this.note.style.display = this.note.textContent ? '' : 'none'
      this.clock.textContent = new Date(nowMs).toLocaleTimeString('zh-TW', { hour12: false })

      const byRoom = new Map(this.plan.map(r => [r.key, []]))
      for (const it of model.items) if (byRoom.has(it.room)) byRoom.get(it.room).push(it)
      for (const r of this.plan) r.label.el.textContent = r.isSocial ? r.name : `${r.name}（${byRoom.get(r.key).length}）`
      this.load = Object.fromEntries(this.plan.map(r => [r.key, byRoom.get(r.key).length]))
      this.seatTeam(model.items.find(it => it.isSession), model.team || null)
      this.isTeamLive = !!model.team
      this.meCaption.el.textContent = api.meText(this.load.office)
      // Something new waits for me: the Office Manager comes up and tells me (Scene.update of main.js).
      const boss = this.agents.get('office')
      if (this.load.office < api.meNotice.told) api.meNotice.told = this.load.office
      if (api.shouldTell(this.load.office, api.meNotice.told) && !boss.carrying && boss.meetingUntil <= nowMs) {
        api.meNotice.told = this.load.office
        this.recall(boss, true)
        this.tellMe(boss, api.tellText(this.load.office))
      }
      this.showNotes(model.bossNotes || [])
      api.fillWatch(this.doc, this.watch, model.watchdog || null, nowMs)
      api.fillInbox(this.doc, this.inbox, model.assigned || null, nowMs, this.on)

      const seen = new Set()
      for (const r of this.plan) {
        byRoom.get(r.key).forEach((it, i) => {
          seen.add(it.id)
          const slot = slotOf(r, i)
          let f = this.folders.get(it.id)
          if (!f) {
            f = this.buildFolder(it, slot, r.floor)
            f.room = r.key
            this.folders.set(it.id, f)
          } else if (f.room !== r.key) {
            this.carry(f, f.room, r.key)
            f.room = r.key
          }
          f.slot.set(slot.x, slot.y, slot.z)
          f.isLive = !!it.live
          const text = api.folderText(it)
          // Folders stand close on a rack: there the label is the number alone, every other one a
          // little higher; a table has room for the state as well.
          f.label.lift = r.kind === 'rack' ? 0.3 + (i % 2) * 0.17 : 0.3
          f.label.el.textContent = r.kind === 'rack' ? text.num : `${text.num} ${text.state}`
          f.label.el.title = text.title
          f.label.el.classList.toggle('is-live', f.isLive)
          f.label.el.classList.toggle('is-returned', !!f.isReturned)
          f.label.el.classList.toggle('is-waiting-me', r.key === 'office')
        })
      }
      for (const [id, f] of this.folders) {
        if (seen.has(id)) continue
        this.folders.delete(id)
        this.said.delete(id)
        this.drop(f)
        f.isGone = true
        this.unlabel(f.label)
        this.later(500, () => {
          if (f.g.parent) f.g.parent.remove(f.g)
          this.picks.splice(this.picks.indexOf(f.g), 1)
        })
      }

      for (const [key, c] of this.agents) {
        const { it, more, bg } = api.workOf(model.items, key)
        c.posture = api.postureOf(it && it.live)
        c.isDebugging = !!(it && it.live.isDebugging)
        if (c.posture !== 'idle' || this.load[key]) this.recall(c)
        c.machine.g.visible = !!bg
        c.machine.part = bg && bg.expected && bg.minutes != null ? Math.min(1, bg.minutes / bg.expected) : null
        c.machine.label.el.textContent = bg ? [it && bg.num !== it.num ? bg.num : '', bg.target, bg.minutes == null ? '' : bg.expected ? `${bg.minutes}/${bg.expected} 分` : `${bg.minutes} 分`].filter(Boolean).join(' · ') : ''
        const text = api.captionOf(key, it, byRoom.get(key), more)
        c.caption.el.textContent = ''
        if (text) {
          c.caption.el.append(this.el('div', 'ho-caption-main', text.main), this.el('div', 'ho-caption-sub', text.sub))
          c.caption.el.title = text.title
        }
      }

      for (const it of model.items) {
        if (!it.said) continue
        const before = this.said.get(it.id)
        this.said.set(it.id, it.said.key)
        const c = this.agents.get(api.THREAD_ROLE[it.said.from])
        if (c) this.lastWork[c.key] = it.num
        if (this.isFirst || before === it.said.key || !c || !it.said.text) continue
        const text = api.clip(`${it.ref}：${it.said.text}`, 70)
        const to = this.agents.get(api.THREAD_ROLE[it.said.to])
        if (it.said.kind === 'objection' && to && to !== c) this.later(2600, () => this.meet(c, to, text))
        else this.say(c, text, 7000)
      }
      this.isFirst = false
    }

    buildFolder(it, slot, floor) {
      const g = new this.T.Group()
      const paper = this.mat(0xf2c94c, { emissive: 0xf2c94c, emissiveIntensity: 0 })
      this.box(0.26, 0.2, 0.05, paper, 0, 0.1, 0, g)
      this.box(0.1, 0.03, 0.05, paper, -0.07, 0.215, 0, g)
      g.position.set(slot.x, slot.y, slot.z)
      g.scale.setScalar(0.01)
      g.userData.onClick = () => this.on.openItem && this.on.openItem(it.id)
      this.floors[floor].add(g)
      this.picks.push(g)
      const f = { g, paper, slot: new this.T.Vector3(slot.x, slot.y, slot.z), heldBy: null, trip: 0, isLive: false, isReturned: false, isGone: false, label: this.label('ho3-item', g, 0.3) }
      f.label.floor = floor
      f.label.el.addEventListener('click', g.userData.onClick)
      return f
    }

    // ---- walking

    walk(c, roomKey, pos, then) { c.queue.push({ room: this.room[roomKey], pos, then }) }

    isAtSeat(c) {
      return !c.path.length && !c.queue.length && Math.hypot(c.g.position.x - c.room.seat.x, c.g.position.z - c.room.seat.z) < 0.05
    }

    goHome(c) {
      this.walk(c, c.key, c.room.seat, () => { c.face = c.room.face })
    }

    // Moves a folder to another room. The agent of the room it leaves, when it is in that room, walks
    // it over through the doors and comes back; otherwise (待交付 and 暫停 have no agent, or the agent
    // is out) the folder goes over by itself.
    carry(f, from, to) {
      const c = this.agents.get(from)
      f.isReturned = to === 'builder' && ['tester', 'security', 'reviewer', 'ready'].includes(from)
      const trip = ++f.trip
      this.drop(f)
      if (c) this.recall(c)
      if (!c || c.carrying || c.activity || roomAt(this.walkPlan, c.g.position) !== c.room) return
      c.queue.length = 0
      c.path.length = 0
      c.carrying = f
      f.heldBy = c
      c.g.add(f.g)
      f.g.position.set(0, 0.42, 0.24)
      f.g.rotation.set(0, 0, 0)
      this.walk(c, to, this.room[to].stand, () => { if (f.trip === trip) this.drop(f) })
      this.goHome(c)
    }

    // Puts a carried folder down where its carrier stands; from there it goes to its slot by itself.
    drop(f) {
      if (!f.heldBy) return
      f.heldBy.carrying = null
      f.heldBy = null
      this.floors[1].attach(f.g)
      f.g.rotation.set(0, 0, 0)
    }

    // ---- talking and free time (the rules of Scene: idleTick, meet, recall)

    say(c, text, ms, isChat = false) {
      const b = c.bubble.el
      b.textContent = text
      b.classList.toggle('is-chat', isChat)
      b.classList.add('is-shown')
      clearTimeout(c.bubbleTimer)
      c.bubbleTimer = setTimeout(() => b.classList.remove('is-shown'), ms)
    }

    meet(a, b, said, tries = 0) {
      const pair = [a, b]
      // Somebody on the way with a folder finishes that first. A real objection waits for it (the one
      // who objects is usually carrying the very folder it sends back); idle chatter is given up.
      if (pair.some(c => c.carrying)) {
        if (said && tries < 30) this.later(1000, () => this.meet(a, b, said, tries + 1))
        return false
      }
      if (this.talkUsers.length) {
        if (!said) return false
        for (const c of [...this.talkUsers]) this.recall(c, true)
      }
      pair.forEach(c => this.recall(c, true))
      this.talkUsers = pair
      const talk = said ? [] : this.api.smallTalk(pair.map(c => c.key), this.lastWork, new Date().getHours())
      const tokens = pair.map(c => ++c.token)
      const together = () => pair.every((c, i) => c.token === tokens[i])
      let here = 0
      pair.forEach((c, i) => {
        const spot = this.talkSpots[i]
        c.activity = { kind: 'talk', isThere: false }
        // A real objection is heard out even if work arrives meanwhile, the walk there included.
        c.meetingUntil = said ? Date.now() + 25000 : 0
        c.queue.length = 0
        this.walk(c, 'break', spot, () => {
          c.face = spot.face
          c.activity.isThere = true
          if (++here < 2 || !together()) return
          if (said) {
            pair.forEach(p => { p.meetingUntil = Date.now() + 7000 })
            this.say(a, said, 7500)
            this.later(9000, () => { if (together()) pair.forEach(p => this.recall(p, true)) })
            return
          }
          talk.forEach(([who, text], n) => this.later(300 + n * 2900, () => { if (together()) this.say(pair[who], text, 2600, true) }))
          this.later(300 + talk.length * 2900, () => { if (together()) pair.forEach(p => this.recall(p, true)) })
        })
      })
      return true
    }

    idleTick() {
      const now = Date.now()
      const isFree = (key, c) => c.posture === 'idle' && !c.activity && !c.carrying && !this.load[key] && this.isAtSeat(c)
      // Work wears the SAN down. Low, and the agent goes to the duck at its first free moment; gone,
      // and it goes now, whatever it is doing. It stays there until the SAN is back.
      const { SAN, sanity, sanOf, sanAfter } = this.api
      const ms = Math.min(10000, now - (this.sanAt || now))
      this.sanAt = now
      this.bossTick(now)
      for (const [key, c] of this.agents) {
        sanity[key] = sanAfter(sanOf(key), c.posture, c.isDebugging, ms)
        const san = sanOf(key)
        // The duck may be upstairs: it comes down for a low SAN (bossTick), and the agent goes once it is there.
        if (san > SAN.low || c.activity || c.carrying || this.greetUsers.duck || !this.isAtSeat(c) || !this.bossHere('duck')) continue
        if (san > 0 && c.posture !== 'idle' && c.posture !== 'waiting' && c.posture !== 'watching') continue
        this.greet(c, 'duck', true)
      }
      for (const [key, c] of this.agents) {
        if (!isFree(key, c) || now < c.nextIdleAt || Math.random() < 0.5) continue
        const spot = this.breakSpots.indexOf(null)
        const others = this.talkUsers.length ? [] : [...this.agents].filter(([k, o]) => o !== c && isFree(k, o)).map(([, o]) => o)
        const pick = Math.random() * 14
        if (pick < 3 && others.length) {
          this.meet(c, others[Math.floor(Math.random() * others.length)])
          continue
        }
        const token = ++c.token
        const still = () => c.token === token
        if (pick < 7 && spot >= 0) {
          // Off to the break room: walk there, drink something, walk back.
          this.breakSpots[spot] = c
          c.activity = { kind: 'break', isThere: false }
          this.walk(c, 'break', this.breakAt(spot), () => {
            c.face = 0
            c.activity.isThere = true
            this.later(between([9000, 16000]), () => { if (still()) this.recall(c, true) })
          })
          continue
        }
        const bosses = Object.keys(this.greetUsers).filter(k => !this.greetUsers[k] && this.bossHere(k))
        if (pick < 9 && bosses.length) {
          this.greet(c, bosses[Math.floor(Math.random() * bosses.length)], false)
          continue
        }
        const act = SEAT_ACTS[Math.floor(Math.random() * SEAT_ACTS.length)]
        c.activity = { kind: act.name, isThere: true }
        this.later(between(act.ms), () => { if (still()) this.recall(c, true) })
      }
    }

    // Off to a boss: walk there, wave with a word for it, walk back. A word with the duck
    // brings the SAN back (stepAgent). isNeeded: the SAN is low, so the agent stays until it is full
    // and work that arrives waits.
    greet(c, who, isNeeded) {
      const { SAN, sanOf } = this.api
      const token = ++c.token
      const spot = this.boss.stands[who]
      this.greetUsers[who] = c
      c.activity = { kind: 'greet', who, isThere: false }
      if (isNeeded) c.meetingUntil = Date.now() + 60000
      c.queue.length = 0
      this.walk(c, 'lounge', spot, () => {
        c.face = spot.face
        c.activity.isThere = true
        this.say(c, isNeeded ? this.api.sanTalk() : this.api.greetTalk(who), 2600, true)
        // The boss turns to it and answers, with a nod.
        this.later(1300, () => {
          if (c.token !== token) return
          const fig = this.bossFigs[who]
          fig.replyTo = { x: spot.x, z: spot.z }
          fig.replyUntil = this.t + 2.8
          fig.bubble.floor = 1
          this.say(fig, this.api.replyTalk(who, isNeeded), 2600, true)
        })
        const stay = isNeeded ? Math.max(3000, ((SAN.max - sanOf(c.key)) / SAN.perSecondGreeting) * 1000 + 600) : between([5000, 8000])
        if (isNeeded) c.meetingUntil = Date.now() + stay
        this.later(stay, () => { if (c.token === token) this.recall(c, true) })
      })
    }

    // The notes I have not acknowledged (the rule of Scene.showNotes of main.js): a card for each
    // on the board under the clock, and whoever wrote one comes to stand before my desk with it until all of its are acknowledged.
    showNotes(notes) {
      const { api } = this
      this.unread = api.unreadNotes(notes, api.noteAcks)
      const key = this.unread.map(n => n.key).join('|')
      if (key !== this.noteKey) {
        this.noteKey = key
        const box = this.noteBoard
        box.textContent = ''
        if (this.unread.length) box.appendChild(this.el('div', 'ho-note-head', `留言（${this.unread.length}）`))
        for (const n of this.unread.slice(0, BOARD_SHOWN)) {
          const card = this.el('div', 'ho-note-card')
          const text = this.el('div', 'ho-note-text', api.clip(n.text, 44))
          text.title = n.text
          const ok = this.el('button', 'ho-note-ok', '確認')
          ok.title = '我看到了：這則留言不再顯示'
          ok.addEventListener('click', e => {
            e.stopPropagation()
            api.noteAcks.add(n.key)
            if (this.on.ackNote) this.on.ackNote(n.key)
            this.showNotes(notes)
          })
          card.append(this.el('div', 'ho-note-who', `${api.BOSS[n.who].name} · ${n.ref}`), text, ok)
          if (n.url && this.on.openUrl) text.addEventListener('click', () => this.on.openUrl(n.url))
          box.appendChild(card)
        }
        if (this.unread.length > BOARD_SHOWN) box.appendChild(this.el('div', 'ho-note-more', `還有 ${this.unread.length - BOARD_SHOWN} 則`))
        this.setFloor(this.floor)
      }
      for (const who of Object.keys(this.bossFigs)) {
        const mine = this.unread.filter(n => n.who === who)
        const fig = this.bossFigs[who]
        if (mine.length && !this.presenting[who] && !fig.isMoving && !this.greetUsers[who]) this.present(who)
        if (!mine.length && this.presenting[who] === 'there') this.dismiss(who)
        if (mine.length && this.presenting[who] === 'there') {
          clearTimeout(fig.bubbleTimer)
          fig.bubble.floor = 2
          fig.bubble.el.textContent = api.noteText(mine[0]) + (mine.length > 1 ? `（共 ${mine.length} 則）` : '')
          fig.bubble.el.classList.remove('is-chat')
          fig.bubble.el.classList.add('is-shown')
        }
      }
    }

    // The way upstairs between a boss's office and my desk: round its own desk, out by its door,
    // along the corridor, in by my door.
    noteWay(who) {
      const my = this.room.myRoom
      const out = this.bossWay(who, 2).slice(0, -2)
      return [...out, { x: my.cx, z: 0 }, { x: my.cx, z: my.doorZ }, this.noteSpots[who]]
    }

    // A boss comes to my desk with its note: from downstairs by the lift, else from its office.
    present(who) {
      const fig = this.bossFigs[who]
      const at = this.api.bossAt[who]
      const my = this.room.myRoom
      this.presenting[who] = 'going'
      fig.isMoving = true
      const arrive = () => { this.presenting[who] = 'there' }
      if (at.floor === 2) {
        fig.path = inLanes(this.noteWay(who).slice(1))
        fig.then = arrive
        return
      }
      fig.path = inLanes(this.bossWay(who, 1).slice(1))
      fig.then = () => {
        fig.g.visible = false
        fig.label.floor = 0
        this.later(500, () => {
          at.floor = 2
          this.floors[2].add(fig.g)
          fig.label.floor = 2
          fig.g.visible = true
          fig.path = inLanes([{ x: this.liftAt.x, z: 0 }, { x: my.cx, z: 0 }, { x: my.cx, z: my.doorZ }, this.noteSpots[who]])
          fig.then = arrive
        })
      }
    }

    // All of its notes are acknowledged: back to its office.
    dismiss(who) {
      const fig = this.bossFigs[who]
      this.presenting[who] = 'leaving'
      fig.bubble.el.classList.remove('is-shown')
      fig.path = inLanes(this.noteWay(who).reverse().slice(1))
      fig.then = () => {
        fig.isMoving = false
        this.presenting[who] = null
        this.api.bossAt[who].nextAt = Date.now() + between(this.api.BOSS_STAY_MS)
      }
    }

    // Puts an agent and what is written over it on a floor, in front of the lift.
    toFloor(c, floor) {
      this.floors[floor].add(c.g)
      c.g.position.set(this.liftAt.x, 0, this.liftAt.z)
      c.g.visible = true
      c.san.floor = c.bubble.floor = floor
      c.isUp = floor === 2
    }

    // The Office Manager goes up to my cubicle (the rule of Scene.tellMe): to the lift, out of sight
    // while it rides, by the corridor of the second floor to my desk, the words, and the same way
    // back. Upstairs nothing is in its way but walls, so its way is given here, not by routeFrom.
    tellMe(c, text) {
      const token = ++c.token
      const still = () => c.token === token
      const my = this.room.myRoom
      const lift = this.room.lift
      const spot = { x: my.cx, z: my.z0 + 2.4 }
      const way = [{ x: lift.cx, z: lift.doorZ }, { x: lift.cx, z: 0 }, { x: my.cx, z: 0 }, { x: my.cx, z: my.doorZ }, spot]
      const go = (path, then) => {
        c.queue.length = 0
        c.leg = { room: null, pos: path[path.length - 1], then }
        c.path = inLanes(path)
      }
      c.activity = { kind: 'tell', isThere: false }
      c.meetingUntil = Date.now() + 60000
      c.queue.length = 0
      c.path.length = 0
      this.walk(c, 'lift', this.liftAt, () => {
        if (!still()) return
        c.g.visible = false
        this.later(500, () => {
          if (!still()) return
          this.toFloor(c, 2)
          go(way.slice(), () => {
            if (!still()) return
            c.face = Math.PI
            c.activity.isThere = true
            this.say(c, text, 3800)
            this.later(4200, () => {
              if (!still()) return
              c.activity.isThere = false
              go([...way].reverse().slice(1).concat([this.liftAt]), () => {
                if (!still()) return
                c.g.visible = false
                this.later(500, () => {
                  if (!still()) return
                  this.toFloor(c, 1)
                  c.meetingUntil = 0
                  this.recall(c, true)
                })
              })
            })
          })
        })
      })
    }

    // Work has come, or a folder has to be carried: whatever the agent did with its free time ends
    // and it walks back to its desk. One that is being told something real hears it out, unless forced.
    recall(c, force = false) {
      if (!c.activity) return
      if (!force && c.meetingUntil > Date.now()) return
      c.token++
      // Called down from upstairs, it is back at the lift of the first floor.
      if (c.isUp || !c.g.visible) this.toFloor(c, 1)
      c.activity = null
      c.meetingUntil = 0
      c.nextIdleAt = Date.now() + between([8000, 16000])
      const spot = this.breakSpots.indexOf(c)
      if (spot >= 0) this.breakSpots[spot] = null
      for (const who of Object.keys(this.greetUsers)) if (this.greetUsers[who] === c) this.greetUsers[who] = null
      if (c.bubble.el.classList.contains('is-chat')) c.bubble.el.classList.remove('is-shown')
      c.queue.length = 0
      c.path.length = 0
      this.goHome(c)
      if (this.talkUsers.includes(c)) {
        const rest = this.talkUsers.filter(o => o !== c)
        this.talkUsers = []
        for (const o of rest) this.recall(o, true)
      }
    }

    // ---- one frame

    step(dt) {
      const t = this.t
      for (const c of this.agents.values()) this.stepAgent(c, t, dt)
      for (const f of this.folders.values()) this.stepFolder(f, t, dt)
      for (const fig of Object.values(this.bossFigs)) this.stepBoss(fig, t, dt)
      for (const fig of Object.values(this.councilFigs)) this.stepCouncil(fig, t, dt)
      if (this.fly) {
        const k = Math.min(1, (t - this.fly.at) / this.fly.secs)
        const e = k * k * (3 - 2 * k)
        this.camera.position.lerpVectors(this.fly.p0, this.fly.p1, e)
        this.controls.target.lerpVectors(this.fly.t0, this.fly.t1, e)
        if (k >= 1) this.fly = null
      }
      this.controls.update()
      this.renderer.render(this.scene, this.camera)
      this.project()
    }

    // Whether another agent on the same floor stands or walks right before this one, in the way it
    // is heading. Two that head for each other do not both wait: the one made first goes first.
    isInTheWay(c) {
      const p = c.g.position
      const h = c.heading
      for (const o of this.agents.values()) {
        if (o === c || !o.g.visible || !!o.isUp !== !!c.isUp) continue
        const dx = o.g.position.x - p.x
        const dz = o.g.position.z - p.z
        const d = Math.hypot(dx, dz)
        if (d > 0.5 || d < 0.02 || dx * h.x + dz * h.z < d * 0.5) continue
        const isComing = !!o.heading && -(o.heading.x * dx + o.heading.z * dz) > d * 0.5
        if (isComing && c.g.id < o.g.id) continue
        return true
      }
      return false
    }

    stepAgent(c, t, dt) {
      if (!c.path.length && c.queue.length) {
        c.leg = c.queue.shift()
        c.path = routeFrom(this.walkPlan, c.g.position, c.leg.room, c.leg.pos)
        // A seat behind a desk by the door (the Office Manager's) is left and reached by its side.
        const side = c.room.sidestep
        if (side) {
          const isHome = c.leg.pos === c.room.seat
          if (!isHome && Math.hypot(c.g.position.x - c.room.seat.x, c.g.position.z - c.room.seat.z) < 0.05) c.path.unshift({ ...side })
          if (isHome) c.path.splice(c.path.length - 1, 0, { ...side })
        }
        c.path = inLanes(c.path)
      }
      const p = c.g.position
      // Somebody who walks past the bosses stops to greet them, when one of them is there.
      const isPassing = c.passUntil > t
      let isWalking = c.path.length > 0 && !isPassing
      if (isWalking) {
        const x0 = p.x
        const to = c.path[0]
        const dx = to.x - p.x
        const dz = to.z - p.z
        const left = Math.hypot(dx, dz)
        const go = WALK * dt
        // Somebody is right in its way: it lets that one go first, for a moment at most.
        if (left > go) c.heading = { x: dx / left, z: dz / left }
        const isHeld = left > go && this.isInTheWay(c)
        if (!isHeld) c.waitSince = 0
        else if (!c.waitSince) c.waitSince = t
        if (isHeld && t - c.waitSince < 1.6) {
          c.face = Math.atan2(dx, dz)
          isWalking = false
        } else if (left <= go) {
          p.set(to.x, 0, to.z)
          c.path.shift()
          if (!c.path.length && c.leg.then) c.leg.then()
        } else {
          p.x += (dx / left) * go
          p.z += (dz / left) * go
          c.face = Math.atan2(dx, dz)
        }
        const mid = this.boss.mid
        if (!c.carrying && !c.isUp && !(c.activity && c.activity.kind === 'greet') && (this.bossHere('bear') || this.bossHere('duck')) && Math.abs(p.z) < HALL - 0.2 && (x0 - mid) * (p.x - mid) < 0) {
          c.passUntil = t + 1.3
          c.face = 0
          this.api.addSan(c.key, this.api.SAN.pass)
        }
      }
      if (!c.path.length) c.heading = null
      const atSeat = !isWalking && this.isAtSeat(c)
      const kind = c.activity && c.activity.isThere ? c.activity.kind : null
      if (atSeat && c.posture === 'watching') c.face = Math.atan2(c.room.machine.x - p.x, c.room.machine.z - p.z)
      else if (atSeat && !kind) c.face = c.room.face
      const turn = Math.atan2(Math.sin(c.face - c.g.rotation.y), Math.cos(c.face - c.g.rotation.y))
      c.g.rotation.y += turn * Math.min(1, dt * 10)

      const [la, ra] = c.arms
      const [ll, rl] = c.legs
      const sw = Math.sin(t * 11)
      const n = c.g.id
      // wave: the raised arm goes from side to side, a greeting.
      let l = 0, r = 0, nod = 0, look = 0, lean = 0, wave = 0
      const posture = atSeat ? c.posture : 'idle'
      if (c.carrying) l = r = -1.25
      else if (isPassing) { r = -2.7; wave = Math.sin(t * 9) * 0.4; nod = 0.12 }
      else if (isWalking) { l = -sw * 0.6; r = sw * 0.6 }
      else if (kind === 'break') r = -1.9 * Math.max(0, Math.sin(t * 0.9 + n))
      else if (kind === 'talk') { l = -0.3; r = -0.3 - 0.5 * Math.max(0, Math.sin(t * 3 + n)) }
      else if (kind === 'greet' || kind === 'tell') { r = -2.7; wave = Math.sin(t * 9) * 0.4; nod = 0.12 }
      else if (kind === 'stretch') l = r = -2.9 + Math.sin(t * 2) * 0.1
      else if (kind === 'nap') nod = 0.55 + Math.sin(t * 1.2) * 0.05
      else if (kind === 'look') look = Math.sin(t * 0.9) * 0.9
      else if (posture === 'coding' || posture === 'testing') { l = -1.15 + Math.sin(t * 17) * 0.12; r = -1.15 + Math.cos(t * 19) * 0.12 }
      else if (posture === 'running') { l = -1.15; r = -1.15 + Math.max(0, Math.sin(t * 5)) * 0.15 }
      else if (posture === 'reading') { l = -1.0; r = -2.3; nod = 0.22 }
      else if (posture === 'waiting') nod = Math.sin(t * 1.5) * 0.06
      la.rotation.x = l
      ra.rotation.x = r
      ra.rotation.z = wave
      ll.rotation.x = isWalking ? sw * 0.7 : 0
      rl.rotation.x = isWalking ? -sw * 0.7 : 0
      c.g.rotation.x += (lean - c.g.rotation.x) * Math.min(1, dt * 8)
      if (kind === 'greet' && c.activity.who === 'duck') this.api.addSan(c.key, this.api.SAN.perSecondGreeting * dt)
      const san = Math.round(this.api.sanOf(c.key))
      if (san !== c.sanShown) {
        c.sanShown = san
        c.san.el.textContent = `SAN ${san}`
        c.san.el.classList.toggle('is-low', san <= this.api.SAN.low)
      }
      c.head.rotation.x += (nod - c.head.rotation.x) * Math.min(1, dt * 6)
      c.head.rotation.y += (look - c.head.rotation.y) * Math.min(1, dt * 4)
      c.body.position.y = 0.5 + (isWalking ? Math.abs(sw) * 0.02 : Math.sin(t * 2 + n) * 0.006)

      // The screen is lit while the agent works at it, red while it is debugging.
      const isOn = posture !== 'idle' && posture !== 'waiting' && posture !== 'watching'
      c.screen.material.emissive.set(c.isDebugging ? 0xe5484d : c.room.color)
      c.screen.material.emissiveIntensity = isOn ? 0.75 + Math.sin(t * 6) * 0.15 : 0.04
      const m = c.machine
      if (m.g.visible) {
        m.ring.rotation.z -= dt * 5
        // The bar fills towards the time the last run took; with nothing to go by it only moves.
        const part = m.part == null ? 0.3 : Math.max(0.04, m.part)
        m.fill.scale.x = part
        m.fill.position.x = m.part == null ? Math.sin(t * 2) * 0.105 : -0.15 * (1 - part)
      }
      m.label.el.style.display = m.g.visible ? '' : 'none'
    }

    stepFolder(f, t, dt) {
      const s = f.g.scale.x
      f.g.scale.setScalar(s + ((f.isGone ? 0.01 : 1) - s) * Math.min(1, dt * 8))
      f.paper.emissiveIntensity = f.isLive ? 0.25 + Math.sin(t * 4) * 0.2 : 0
      f.paper.color.set(f.isReturned ? 0xff8f7a : 0xf2c94c)
      if (f.heldBy || f.isGone) return
      // On its own a folder rises over the walls while it is far from its slot.
      const p = f.g.position
      const far = Math.hypot(f.slot.x - p.x, f.slot.z - p.z)
      const k = Math.min(1, dt * 5)
      p.x += (f.slot.x - p.x) * k
      p.z += (f.slot.z - p.z) * k
      p.y += ((far > 0.5 ? 1.3 : f.slot.y) - p.y) * Math.min(1, dt * 7)
    }

    project() {
      const w = this.host.clientWidth
      const h = this.host.clientHeight
      const v = (this.tmp = this.tmp || new this.T.Vector3())
      for (const l of this.labels) {
        if (l.obj) l.obj.getWorldPosition(v)
        else v.copy(l.pos)
        v.y += l.lift
        v.project(this.camera)
        const isOff = l.floor !== this.floor || v.z > 1 || Math.abs(v.x) > 1.15 || Math.abs(v.y) > 1.15
        l.el.style.visibility = isOff ? 'hidden' : ''
        if (!isOff) l.el.style.transform = `translate(-50%, ${l.below ? '0' : '-100%'}) translate(${(((v.x + 1) / 2) * w).toFixed(1)}px, ${(((1 - v.y) / 2) * h).toFixed(1)}px)`
      }
    }

    destroy() {
      this.win.cancelAnimationFrame(this.raf)
      clearInterval(this.idleTimer)
      for (const t of this.timers) clearTimeout(t)
      for (const c of [...this.agents.values(), ...Object.values(this.bossFigs)]) clearTimeout(c.bubbleTimer)
      this.timers.clear()
      this.renderer.domElement.removeEventListener('pointerdown', this.onDown)
      this.renderer.domElement.removeEventListener('pointerup', this.onUp)
      this.controls.dispose()
      this.scene.traverse(o => {
        if (o.geometry) o.geometry.dispose()
        if (o.material) o.material.dispose()
      })
      this.renderer.dispose()
      this.renderer.forceContextLoss()
      this.host.textContent = ''
      this.host.classList.remove('ho-host', 'ho-three')
    }
  }

  const out = { ThreeScene, layout, slotOf, roomAt, routeFrom, bossesOf, inLanes, HALL, LANE }
  if (typeof module !== 'undefined' && module.exports) module.exports = out
  else globalThis.HuddleThreeView = out
})()
