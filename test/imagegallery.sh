#!/bin/bash
# Tests the ImageGallery library (src/imagegallery/) against a running SilverBullet whose test space was
# built with `make testspace` (`make test-workflow` does that and runs this script before test/workflow.sh):
#
#   test/imagegallery.sh <space URL, e.g. http://localhost:3000/test> <API token>
#
# Same method as test/utilities.sh: every case is a Lua script sent to the Runtime API
# (/.runtime/lua_script) that collects the failures of its checks in the list F and returns them as one
# text; an empty text is a pass. The cases read the eight images of test/space/Images/ and the settings
# the Makefile writes for IG_* (Images, 3 x 2 boxes of 200 x 150). A virtual page has no file, so its
# content is tested through ImageGallery.viewPage. Needs bash, curl and jq.
set -u
url=$1 token=$2
failed=0 passed=0

# lua <script>: runs a Lua script in the space; prints its result, or "ERROR: <message>"
lua() {
	local answer
	answer=$(curl -sS -H "Authorization: Bearer $token" --data-binary "$1" "$url/.runtime/lua_script") || { echo "ERROR: no answer"; return; }
	if [ "$(printf '%s' "$answer" | jq 'has("error")' 2>/dev/null)" = "true" ]; then
		printf 'ERROR: %s' "$(printf '%s' "$answer" | jq -r '.error')"
	else
		printf '%s' "$answer" | jq -r '.result // ""'
	fi
}

# The helpers every case starts with
read -r -d '' PRELUDE <<'LUA'
F = {}
local function check(ok, message) if not ok then table.insert(F, message) end end
local function eq(actual, expected, message)
	if actual ~= expected then table.insert(F, message .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual)) end
end
-- how often `needle` (plain text) occurs in `text`
local function count(text, needle)
	local n, from = 0, 1
	while true do
		local at = string.find(text, needle, from, true)
		if at == nil then return n end
		n = n + 1
		from = at + #needle
	end
end
LUA

# case_ <name> <script>: a pass when the script returns nothing
case_() {
	local name=$1 body=$2 result
	result=$(lua "$PRELUDE"$'\n'"$body"$'\nreturn table.concat(F, "; ")')
	if [ -z "$result" ]; then
		passed=$((passed + 1))
		echo "ok   $name"
	else
		failed=$((failed + 1))
		echo "FAIL $name: $result"
	fi
}

# The library is live and the images are listed (the client caches the Lua environment).
echo "Waiting for ImageGallery..."
live=""
for _ in $(seq 1 90); do
	live=$(lua 'if ImageGallery == nil or ImageGallery.listImages == nil then return "false" end
return tostring(#ImageGallery.listImages("Images") == 8)')
	[ "$live" = "true" ] && break
	sleep 2
done
if [ "$live" != "true" ]; then
	echo "ImageGallery is not live in the space, or the test images are missing ($live)"
	exit 1
fi

case_ "configuration: defaults and the settings of the test space" '
eq(ImageGallery.defaults.directory, "", "default directory")
eq(ImageGallery.defaults.cols, 3, "default cols")
eq(ImageGallery.defaults.rows, 3, "default rows")
eq(ImageGallery.defaults.width, 200, "default width")
eq(ImageGallery.defaults.height, 200, "default height")
local c = ImageGallery.config()
eq(c.directory, "Images", "configured directory")
eq(c.cols, 3, "configured cols")
eq(c.rows, 2, "configured rows")
eq(c.width, 200, "configured width")
eq(c.height, 150, "configured height")
'

case_ "dimension, parsePair, normalizeDirectory, displayDirectory" '
eq(ImageGallery.dimension(4, 9), 4, "a number")
eq(ImageGallery.dimension("5", 9), 5, "a numeric text")
eq(ImageGallery.dimension(3.7, 9), 3, "floored")
eq(ImageGallery.dimension(0, 9), 9, "zero falls back")
eq(ImageGallery.dimension(-2, 9), 9, "negative falls back")
eq(ImageGallery.dimension(nil, 9), 9, "nil falls back")
eq(ImageGallery.dimension("abc", 9), 9, "text falls back")
eq(ImageGallery.dimension(nil, nil), 1, "no fallback gives 1")
local a, b = ImageGallery.parsePair("4x3", 1, 1)
eq(a .. "," .. b, "4,3", "4x3")
a, b = ImageGallery.parsePair(" 320 X 240 ", 1, 1)
eq(a .. "," .. b, "320,240", "spaces and capital X")
a, b = ImageGallery.parsePair("2*5", 1, 1)
eq(a .. "," .. b, "2,5", "star")
a, b = ImageGallery.parsePair("nonsense", 7, 8)
eq(a .. "," .. b, "7,8", "unparsable falls back")
a, b = ImageGallery.parsePair(nil, 7, 8)
eq(a .. "," .. b, "7,8", "nil falls back")
eq(ImageGallery.normalizeDirectory("/Images/"), "Images", "slashes")
eq(ImageGallery.normalizeDirectory("//a/b//"), "a/b", "several slashes")
eq(ImageGallery.normalizeDirectory("/"), "", "root")
eq(ImageGallery.normalizeDirectory(nil), "", "nil")
eq(ImageGallery.displayDirectory(""), "/", "root shown")
eq(ImageGallery.displayDirectory("Images"), "Images", "directory shown")
'

case_ "isImage: content type first, then the extension" '
check(ImageGallery.isImage({ name = "a.bin", contentType = "image/png" }), "image/ content type")
check(not ImageGallery.isImage({ name = "a.png", contentType = "text/plain" }), "content type beats extension")
check(ImageGallery.isImage({ name = "a.PNG" }), "extension, upper case")
check(ImageGallery.isImage({ name = "a.webp", contentType = "" }), "empty content type")
check(ImageGallery.isImage({ name = "x", extension = "svg" }), "extension field")
check(not ImageGallery.isImage({ name = "a.pdf" }), "pdf")
check(not ImageGallery.isImage({ name = "noextension" }), "no extension")
'

case_ "listImages: sorted, not recursive, only the directory" '
local images = ImageGallery.listImages("Images")
eq(#images, 8, "eight images")
eq(images[1].name, "Images/01-red-landscape.png", "first by name")
eq(images[8].name, "Images/08-grey-landscape.png", "last by name")
eq(#ImageGallery.listImages("Nowhere"), 0, "no such directory")
eq(#ImageGallery.listImages("Imag"), 0, "a prefix is not a directory")
for _, d in ipairs(ImageGallery.listImages("")) do
	check(not string.find(d.name, "/", 1, true), "root listing holds only top level documents: " .. d.name)
end
'

case_ "documentUrl, viewRef, directive" '
eq(ImageGallery.documentUrl("Images/a.png"), ".fs/Images/a.png", "plain")
eq(ImageGallery.documentUrl("a b#c?d%e:f.png"), ".fs/a%20b%23c%3Fd%25e%3Af.png", "escaped")
eq(ImageGallery.viewRef("Images/a.png"), "imageGallery:Images/a.png:view", "reference")
for _, ch in ipairs({ "@", "#", "|", "<", ">", "$" }) do
	eq(ImageGallery.viewRef("a" .. ch .. "b.png"), nil, "no reference for " .. ch)
end
eq(ImageGallery.directive("Images", 3, 2, 200, 150), "${ImageGallery.imageGallery(\"Images\", 3, 2, 200, 150)}", "directive")
eq(imageGallery, ImageGallery.imageGallery, "shorthand")
'

# The click handler of a navigation button finishes after the Lua call returns, so the widget is kept in
# the global IG_W, and the result of a click is read by the next case, after a pause.
case_ "a paginated gallery: 8 images, 3 x 2 boxes, then Next" '
ImageGallery.state = {}
IG_W = ImageGallery.imageGallery("Images", 3, 2, 200, 150)
local root = IG_W.html
local html = root.outerHTML
eq(IG_W.display, "block", "block widget")
eq(count(html, "image-gallery-thumbnail"), 6, "six thumbnails on the first page")
eq(root.querySelectorAll(".image-gallery-nav").length, 2, "two navigation buttons")
check(string.find(html, "Page 1 of 2 (8 images)", 1, true) ~= nil, "label of page 1")
check(string.find(html, "loading=\"lazy\"", 1, true) ~= nil, "lazy thumbnails")
check(string.find(html, "src=\".fs/Images/01-red-landscape.png\"", 1, true) ~= nil, "first image url")
check(string.find(html, "repeat(3,200px)", 1, true) ~= nil, "grid columns")
check(string.find(html, "width:200px;height:150px", 1, true) ~= nil, "bounding box")
eq(ImageGallery.state["Images|3|2"], 1, "state is page 1")
local buttons = root.querySelectorAll(".image-gallery-nav")
check(buttons[1].disabled == true, "Previous disabled on page 1")
check(buttons[2].disabled ~= true, "Next enabled on page 1")
buttons[2].click()
'
sleep 2

case_ "page 2 after Next, then Previous" '
local root = IG_W.html
local html = root.outerHTML
eq(ImageGallery.state["Images|3|2"], 2, "state is page 2 after Next")
check(string.find(html, "Page 2 of 2 (8 images)", 1, true) ~= nil, "label of page 2")
eq(count(html, "image-gallery-thumbnail"), 8, "the second grid was built")
local buttons = root.querySelectorAll(".image-gallery-nav")
check(buttons[2].disabled == true, "Next disabled on page 2")
check(buttons[1].disabled ~= true, "Previous enabled on page 2")
local grids = root.querySelectorAll(".image-gallery-grid")
eq(grids.length, 2, "two grids")
eq(grids[1].style.display, "none", "first grid hidden")
eq(grids[2].style.display, "grid", "second grid shown")
buttons[1].click()
'
sleep 2

case_ "page 1 again after Previous, and a re-render" '
local root = IG_W.html
eq(ImageGallery.state["Images|3|2"], 1, "state back on page 1")
check(string.find(root.outerHTML, "Page 1 of 2 (8 images)", 1, true) ~= nil, "label of page 1 again")
local grids = root.querySelectorAll(".image-gallery-grid")
eq(grids[1].style.display, "grid", "first grid shown again")
IG_W = nil
ImageGallery.state["Images|3|2"] = 2
local again = ImageGallery.imageGallery("Images", 3, 2, 200, 150)
check(string.find(again.html.outerHTML, "Page 2 of 2", 1, true) ~= nil, "a re-render resumes on page 2")
ImageGallery.state["Images|3|2"] = 99
again = ImageGallery.imageGallery("Images", 3, 2, 200, 150)
check(string.find(again.html.outerHTML, "Page 2 of 2", 1, true) ~= nil, "a stale page is clamped")
ImageGallery.state = {}
'

case_ "a single page gallery has no navigation, and thumbnails carry the image" '
ImageGallery.state = {}
local root = ImageGallery.imageGallery("Images", 4, 2, 120, 120).html
local html = root.outerHTML
eq(count(html, "image-gallery-thumbnail"), 8, "eight thumbnails")
eq(count(html, "image-gallery-nav"), 0, "no buttons")
eq(count(html, "image-gallery-page"), 0, "no label")
check(string.find(html, "repeat(4,120px)", 1, true) ~= nil, "grid columns")
local thumbs = root.querySelectorAll(".image-gallery-thumbnail")
eq(thumbs[2].title, "Images/02-green-portrait.png", "title of the second thumbnail")
eq(thumbs[2].querySelector("img").alt, "Images/02-green-portrait.png", "alt text")
'

case_ "defaults from the configuration, and invalid arguments" '
ImageGallery.state = {}
local html = ImageGallery.imageGallery().html.outerHTML
eq(count(html, "image-gallery-thumbnail"), 6, "3 x 2 from the configuration")
check(string.find(html, "Page 1 of 2 (8 images)", 1, true) ~= nil, "label")
check(string.find(html, "width:200px;height:150px", 1, true) ~= nil, "configured box")
html = ImageGallery.imageGallery("/Images/", 0, "x", -5, nil).html.outerHTML
eq(count(html, "image-gallery-thumbnail"), 6, "invalid sizes fall back to the configuration")
ImageGallery.state = {}
'

case_ "an empty directory" '
local w = ImageGallery.imageGallery("Nowhere")
local text = tostring(w.markdown) .. tostring(w.html) .. tostring(w.html and w.html.outerHTML)
check(string.find(text, "no image found in", 1, true) ~= nil, "message: " .. text)
check(string.find(text, "Nowhere", 1, true) ~= nil, "names the directory")
'

case_ "virtual page imageGallery:<path>:view" '
local page = ImageGallery.viewPage("Images/03-blue-square.png:view")
eq(page, "# 03-blue-square.png\n\n![[Images/03-blue-square.png]]\n\n" ..
	"[[imageGallery:Images/02-green-portrait.png:view|‹ Previous]] · 3 of 8 in `Images` · [[imageGallery:Images/04-orange-wide.png:view|Next ›]]\n\n" ..
	"Document: [[Images/03-blue-square.png]]", "a middle image")
page = ImageGallery.viewPage("Images/01-red-landscape.png:view")
check(string.find(page, "Previous", 1, true) == nil and string.find(page, "1 of 8 in `Images`", 1, true) ~= nil, "first image has no Previous")
page = ImageGallery.viewPage("Images/08-grey-landscape.png:view")
check(string.find(page, "Next", 1, true) == nil and string.find(page, "8 of 8 in `Images`", 1, true) ~= nil, "last image has no Next")
eq(ImageGallery.viewPage("Images/nothing.png:view"), "# Image not found\n\nNo image `Images/nothing.png` in this space.\n", "unknown image")
eq(ImageGallery.viewPage("Images/03-blue-square.png"), "# Not an image\n\n`Images/03-blue-square.png` is not an ImageGallery reference.\n", "no suffix")
'

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
