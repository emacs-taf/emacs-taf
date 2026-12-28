extends RefCounted
## Shared publisher for native frame canvases.
## SPDX-License-Identifier: GPL-3.0-or-later
##
## A game composes its canvas from a background image plus ordered draw
## operations.  In `rgba' mode (for `egfx' GPU surfaces) this class repaints
## only the dirty strips into a tightly packed WIDTH x HEIGHT RGBA8 buffer and
## publishes it atomically as `frame-<id>.rgba', skipping PNG encoding and
## slicing entirely.  In `strips' mode (fallback when GPU presentation is
## unavailable) it encodes only the changed strips as numbered PNG files in
## parallel on the worker pool.  Old files are retired only after KEEP /
## KEEP_RAW newer versions exist.
##
## The game keeps ownership of its artwork, layers and simulation; it paints
## `base' directly, calls `mark_all()' or `mark_rows()' after changing it, and
## records each frame's sprites with `draw()'.  A game script loads this class
## from the bridge's directory, exposed as `Engine.get_meta("gamekit_native_dir")'.

const CLEAR := Color(0, 0, 0, 0)
## File versions kept per strip; older ones are deleted after a publication.
const KEEP := 16
## Raw frame versions kept in `rgba' mode; older ones are deleted after publish.
const KEEP_RAW := 4

## Publication format: "strips" (per-line PNGs) or "rgba" (whole RGBA8 buffer).
var publish_format := "strips"
## Device pixels per logical block, as configured by the application.
var block := 16
## Device pixel height of one strip, as configured by the application.
var line := 16
## Device pixel canvas width.
var width := 0
## Device pixel canvas height.
var height := 0
## Number of strips covering HEIGHT.
var strips := 0
## Background layer the game paints; the size of the configured canvas.
var base: Image = null
## Composed canvas: WIDTH x HEIGHT in `rgba' mode, WIDTH x (STRIPS * LINE) in `strips' mode.
var frame: Image = null
## Draw operations of the frame being composed.
var ops: Array = []
## Per-strip operation signatures of the last composed frame.
var signatures := PackedStringArray()
## Strips to repaint on the next publication.
var dirty := PackedByteArray()
## Publication id of each strip's newest file.
var serials := PackedInt32Array()
## File paths kept per strip, oldest first.
var versions: Array = []
## File paths kept in `rgba' mode, oldest first.
var raw_versions: Array = []
## Id of the newest complete publication.
var published := 0
## Directory holding the published frame files.
var directory := ""
var batch := PackedInt32Array()
var batch_id := 0
var rendered_strips: Array = []
var failures := PackedStringArray()
var mutex := Mutex.new()

## Choose "strips" (per-line PNGs) or "rgba" (tight RGBA8 frame file).
func set_format(fmt: String) -> void:
	if fmt != "strips" and fmt != "rgba":
		return
	if fmt == publish_format:
		return
	publish_format = fmt
	if width > 0 and height > 0:
		var frame_h := height if publish_format == "rgba" else strips * line
		frame = Image.create_empty(width, frame_h, false, Image.FORMAT_RGBA8)
		signatures.fill("")
		dirty.fill(1)
	published = 0

## Adopt DEVICE_BLOCK pixels per logical block, DEVICE_LINE pixels per strip
## and a canvas of CANVAS_WIDTH x CANVAS_HEIGHT device pixels.  A changed shape
## reallocates BASE and FRAME and repaints every strip on the next publication;
## a game that repaints BASE for another reason calls `mark_all()'.
func configure(device_block: int, device_line: int, canvas_width: int, canvas_height: int) -> void:
	if device_block <= 0 or device_line <= 0 or canvas_width <= 0 or canvas_height <= 0:
		push_error("frame_strips.configure requires positive dimensions")
		return
	var new_strips := ceili(float(canvas_height) / device_line)
	var frame_h := canvas_height if publish_format == "rgba" else new_strips * device_line
	var reshape: bool = (frame == null or canvas_width != width or canvas_height != height
		or device_line != line or frame.get_height() != frame_h)
	block = device_block
	line = device_line
	if reshape:
		width = canvas_width
		height = canvas_height
		var previous := versions.size()
		if new_strips < previous:
			for index in range(new_strips, previous):
				for old_path in versions[index]:
					DirAccess.remove_absolute(old_path)
		strips = new_strips
		base = Image.create_empty(width, height, false, Image.FORMAT_RGBA8)
		frame = Image.create_empty(width, frame_h, false, Image.FORMAT_RGBA8)
		signatures.resize(strips)
		signatures.fill("")
		dirty.resize(strips)
		dirty.fill(1)
		serials.resize(strips)
		versions.resize(strips)
		for index in range(previous, strips):
			versions[index] = []
	published = 0

## Start a frame: drop the previous frame's draw operations.
func begin() -> void:
	ops.clear()

## Record IMAGE's SOURCE rectangle (all of it by default) at device pixel AT.
## KEY identifies the drawing for change detection; an empty KEY draws a
## background-derived layer whose changes the game marks itself.
func draw(key: String, image: Image, at: Vector2i, source := Rect2i()) -> void:
	ops.append([key, image, Rect2i(Vector2i.ZERO, image.get_size()) if source.size == Vector2i.ZERO else source, at])

## Mark the strips covering device pixel rows TOP to BOTTOM; call after
## changing BASE over that range.
func mark_rows(top: int, bottom: int) -> void:
	if strips == 0 or bottom <= top:
		return
	var first := clampi(top / line, 0, strips - 1)
	var last := clampi((bottom - 1) / line, 0, strips - 1)
	for index in range(first, last + 1):
		dirty[index] = 1

## Mark every strip dirty; call after changing BASE over the whole canvas.
func mark_all() -> void:
	dirty.fill(1)

func _remove_tracked_files() -> void:
	for kept in versions:
		for old_path in kept:
			DirAccess.remove_absolute(old_path)
	for old_raw in raw_versions:
		DirAccess.remove_absolute(old_raw)

## Repaint and write the changed frame data of frame ID into TARGET.
## Return "" on success or a message describing the write failure.
func publish(target: String, id: int) -> String:
	if target != directory:
		if not directory.is_empty():
			_remove_tracked_files()
		directory = target
		for index in strips:
			versions[index] = []
		raw_versions.clear()
		dirty.fill(1)
	_finish()
	batch.clear()
	for index in strips:
		if dirty[index]:
			batch.append(index)
	if batch.is_empty():
		return ""
	if publish_format == "rgba":
		return _publish_rgba(id)
	batch_id = id
	failures.clear()
	var task := WorkerThreadPool.add_group_task(_write, batch.size(), -1, true, "GameKit frame strips")
	WorkerThreadPool.wait_for_group_task_completion(task)
	if not failures.is_empty():
		return failures[0]
	for index in batch:
		var kept: Array = versions[index]
		kept.append(_strip_path(index, id))
		while kept.size() > KEEP:
			DirAccess.remove_absolute(kept.pop_front())
		serials[index] = id
		dirty[index] = 0
	published = id
	return ""

func _paint_batch(n: int) -> void:
	var index := batch[n]
	var top := index * line
	var strip_h := mini(line, height - top)
	if strip_h > 0:
		rendered_strips[n] = _render_strip(top, top + strip_h)

func _publish_rgba(id: int) -> String:
	rendered_strips.resize(batch.size())
	if batch.size() > 1:
		var task := WorkerThreadPool.add_group_task(_paint_batch, batch.size(), -1, true, "GameKit frame paint")
		WorkerThreadPool.wait_for_group_task_completion(task)
	else:
		_paint_batch(0)
	# Assemble strips into the shared frame Image exclusively on the main thread
	# so WorkerThreadPool tasks never race on Image's internal CoW buffer.
	for n in range(batch.size()):
		var strip_img: Image = rendered_strips[n]
		if strip_img != null:
			frame.blit_rect(strip_img, Rect2i(Vector2i.ZERO, strip_img.get_size()), Vector2i(0, batch[n] * line))
	rendered_strips.clear()
	var path := _raw_path(id)
	var tmp := "%s.%d.%d.tmp" % [path, OS.get_process_id(), id]
	var file := FileAccess.open(tmp, FileAccess.WRITE)
	if file == null:
		return "Cannot write frame file: " + error_string(FileAccess.get_open_error())
	file.store_buffer(frame.get_data())
	file.close()
	var result := DirAccess.rename_absolute(tmp, path)
	if result != OK:
		DirAccess.remove_absolute(tmp)
		return "Cannot publish frame file: " + error_string(result)
	raw_versions.append(path)
	while raw_versions.size() > KEEP_RAW:
		DirAccess.remove_absolute(raw_versions.pop_front())
	for index in batch:
		serials[index] = id
		dirty[index] = 0
	published = id
	return ""

## Describe the newest publication for the observation.
func description() -> Dictionary:
	if publish_format == "rgba":
		return {"id": published, "block": block, "line": line, "width": width, "height": height,
			"format": "rgba8", "raw": "frame-%d.rgba" % published}
	return {"id": published, "block": block, "line": line, "width": width, "strips": Array(serials)}

## Mark strips whose operation signatures changed since the last frame.
func _finish() -> void:
	var tags: Array = []
	tags.resize(strips)
	tags.fill("")
	for op in ops:
		var at: Vector2i = op[3]
		var top := maxi(at.y, 0)
		var bottom := mini(at.y + op[2].size.y, height)
		if top >= bottom or op[0].is_empty():
			continue
		var tag := "%s@%d,%d|" % [op[0], at.x, at.y]
		for strip in range(top / line, (bottom - 1) / line + 1):
			tags[strip] += tag
	for index in strips:
		var signature: String = tags[index]
		if signature != signatures[index]:
			signatures[index] = signature
			dirty[index] = 1

## Render device rows TOP to BOTTOM into a private Image without mutating FRAME.
func _render_strip(top: int, bottom: int) -> Image:
	var strip_h := bottom - top
	var strip := Image.create_empty(width, strip_h, false, Image.FORMAT_RGBA8)
	var limit := mini(bottom, height)
	if limit > top:
		strip.blit_rect(base, Rect2i(0, top, width, limit - top), Vector2i.ZERO)
	if bottom > limit:
		strip.fill_rect(Rect2i(0, maxi(top, limit) - top, width, bottom - maxi(top, limit)), CLEAR)
	for op in ops:
		var source: Rect2i = op[2]
		var at: Vector2i = op[3]
		var first := maxi(at.y, top)
		var last := mini(at.y + source.size.y, limit)
		if first < last:
			strip.blend_rect(op[1], Rect2i(source.position.x, source.position.y + first - at.y, source.size.x, last - first), Vector2i(at.x, first - top))
	return strip

## Encode and atomically write the batch's Nth strip; runs on the worker pool.
func _write(n: int) -> void:
	var index := batch[n]
	var top := index * line
	var image := _render_strip(top, top + line)
	if (index + 1) * line <= height:
		image.convert(Image.FORMAT_RGB8)
	var path := _strip_path(index, batch_id)
	var tmp := "%s.%d.%d.%d.tmp" % [path, OS.get_process_id(), batch_id, n]
	var file := FileAccess.open(tmp, FileAccess.WRITE)
	if file == null:
		failure("Cannot write frame file: " + error_string(FileAccess.get_open_error()))
		return
	file.store_buffer(image.save_png_to_buffer())
	file.close()
	var result := DirAccess.rename_absolute(tmp, path)
	if result != OK:
		DirAccess.remove_absolute(tmp)
		failure("Cannot publish frame file: " + error_string(result))

## Record one write failure for the publishing thread.
func failure(message: String) -> void:
	mutex.lock()
	failures.append(message)
	mutex.unlock()

func _strip_path(index: int, id: int) -> String:
	return "%s/%d-%d.png" % [directory, index, id]

func _raw_path(id: int) -> String:
	return "%s/frame-%d.rgba" % [directory, id]
