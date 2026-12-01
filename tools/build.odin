// Build tool. Run from the repo root:
//
//   odin run tools -out:tools/ome-build -- [run|check|release|run-release] <target>
//
// <target> is a game package directory, e.g. examples/huntinggrounds. It is built
// against the engine via -collection:ome=src and launched from its own directory.
//
// `-out` matters: without it the executable is named after the package directory
// and dropped into the current folder, where it can collide with `build/`.
package omebuild

import "core:debug/pe"
import "core:fmt"
import "core:os"
import "core:strings"

Command :: enum {
	Run,
	Check,
	Release,
	RunRelease,
}

APP_NAME :: "ome"
APP_DISPLAY_NAME :: "Ome"
APP_IDENTIFIER :: "com.vlntnnmlv.ome"
APP_VERSION :: "0.1.0"

OUT_DIR :: "build"
RELEASE_DIR :: OUT_DIR + "/release"
DIST_DIR :: "dist"

EXE_EXTENSION :: ".exe" when ODIN_OS == .Windows else ""

SHADER_SOURCE :: "assets/shaders/shader.slang"
SHADER_OUT_DIR :: OUT_DIR + "/shaders"

// vendor:lua/5.4 ships prebuilt libraries only for Windows and Linux amd64.
// Everywhere else it links "system:lua5.4", which we supply as a static library.
LUA_FROM_SOURCE :: ODIN_OS == .Darwin || (ODIN_OS == .Linux && ODIN_ARCH != .amd64)

LUA_VERSION :: "5.4.9"
LUA_SRC :: "vendor/lua"
LUA_OBJ :: OUT_DIR + "/obj/lua"
LUA_LIB_DIR :: OUT_DIR + "/lib"
LUA_LIB :: LUA_LIB_DIR + "/liblua5.4.a"

when ODIN_OS == .Darwin {
	LUA_PLATFORM :: "-DLUA_USE_MACOSX"
} else when ODIN_OS == .Linux {
	LUA_PLATFORM :: "-DLUA_USE_LINUX"
}

main :: proc() {
	if !os.is_directory("src/") {
		fmt.eprintln("build: run from the repo root")
		os.exit(1)
	}

	target: string
	if len(os.args) > 2 {
		target = os.args[2]
	} else {
		fmt.eprintln("usage: build [run|check|release|run-release] <target>")
		os.exit(1)
	}

	command := Command.Run
	switch os.args[1] {
	case "run":
		command = .Run
	case "check":
		command = .Check
	case "release":
		command = .Release
	case "run-release":
		command = .RunRelease
	case:
		fmt.eprintln("usage: build [run|check|release|run-release] <target>")
		os.exit(1)
	}

	ok := compile_shaders()
	when LUA_FROM_SOURCE {
		if command != .Check {
			ok = ok && build_lua()
		}
	}

	switch command {
	case .Check:
		ok = ok && odin_command("check", target, debug = true, out = "")
	case .Run:
		exe := OUT_DIR + "/" + APP_NAME + EXE_EXTENSION
		ok = ok && odin_command("build", target, debug = true, out = exe) && launch(exe, target)
	case .Release:
		ok = ok && package_release(target)
	case .RunRelease:
		exe := OUT_DIR + "/" + APP_NAME + EXE_EXTENSION
		ok = ok && odin_command("build", target, debug = false, out = exe) && launch(exe, target)
	}

	if !ok {
		os.exit(1)
	}
}

// Runs a command with this process' stdin/stdout/stderr, so output shows up live.
// An empty working_dir keeps the current one.
exec :: proc(command: []string, working_dir := "") -> bool {
	fmt.println(">", strings.join(command, " ", context.temp_allocator))
	process, err := os.process_start(
		{
			working_dir = working_dir,
			command = command,
			stdout = os.stdout,
			stderr = os.stderr,
			stdin = os.stdin,
		},
	)
	if err != nil {
		fmt.eprintfln("build: couldn't start '%s': %v", command[0], err)
		return false
	}

	state, wait_err := os.process_wait(process)
	if wait_err != nil {
		fmt.eprintfln("build: couldn't wait for '%s': %v", command[0], wait_err)
		return false
	}
	if state.exit_code != 0 {
		fmt.eprintfln("build: '%s' exited with %d", command[0], state.exit_code)
		return false
	}
	return true
}

// Runs a command and returns its stdout. Used where the output is data, not a log.
exec_capture :: proc(command: []string) -> (string, bool) {
	state, stdout, stderr, err := os.process_exec({command = command}, context.temp_allocator)
	if err != nil {
		fmt.eprintfln("build: couldn't start '%s': %v", command[0], err)
		return "", false
	}
	if state.exit_code != 0 {
		fmt.eprintfln("build: '%s' failed:\n%s", command[0], string(stderr))
		return "", false
	}
	return string(stdout), true
}

make_directory :: proc(path: string) -> bool {
	err := os.make_directory_all(path)
	if err != nil && err != .Exist {
		fmt.eprintfln("build: couldn't create '%s': %v", path, err)
		return false
	}
	return true
}

copy_file :: proc(destination, source: string) -> bool {
	if err := os.copy_file(destination, source); err != nil {
		fmt.eprintfln("build: couldn't copy '%s' to '%s': %v", source, destination, err)
		return false
	}
	return true
}

write_file :: proc(path, contents: string) -> bool {
	if err := os.write_entire_file(path, contents); err != nil {
		fmt.eprintfln("build: couldn't write '%s': %v", path, err)
		return false
	}
	return true
}

// The SPIR-V is embedded into the executable with #load (gpu/shader.odin),
// so this has to run before `odin build` / `odin check`.
compile_shaders :: proc() -> bool {
	if !make_directory(SHADER_OUT_DIR) {
		return false
	}
	return exec(
		{
			"slangc",
			SHADER_SOURCE,
			"-target",
			"spirv",
			"-entry",
			"vertex_main",
			"-stage",
			"vertex",
			"-entry",
			"fragment_main",
			"-stage",
			"fragment",
			"-fvk-use-entrypoint-name",
			"-matrix-layout-column-major",
			"-o",
			SHADER_OUT_DIR + "/shader.spv",
		},
	)
}

// Builds once; delete build/lib/liblua5.4.a to force a rebuild.
build_lua :: proc() -> bool {
	when !LUA_FROM_SOURCE {
		return true
	} else {
		if os.exists(LUA_LIB) {
			return true
		}
		if !os.exists(LUA_SRC) && !fetch_lua() {
			return false
		}

		fmt.println("building liblua...")
		if !make_directory(LUA_LIB_DIR) || !make_directory(LUA_OBJ) {
			return false
		}

		entries, err := os.read_all_directory_by_path(LUA_SRC, context.temp_allocator)
		if err != nil {
			fmt.eprintfln("build: couldn't read '%s': %v", LUA_SRC, err)
			return false
		}

		archive := make([dynamic]string, context.temp_allocator)
		append(&archive, "ar", "rcs", LUA_LIB)

		for entry in entries {
			if !strings.has_suffix(entry.name, ".c") {
				continue
			}
			name := strings.trim_suffix(entry.name, ".c")
			if name == "lua" || name == "luac" {
				continue // standalone interpreter and compiler, both have main()
			}

			object := fmt.tprintf("%s/%s.o", LUA_OBJ, name)
			source := fmt.tprintf("%s/%s", LUA_SRC, entry.name)
			if !exec({"cc", "-O2", "-std=gnu99", LUA_PLATFORM, "-c", source, "-o", object}) {
				return false
			}
			append(&archive, object)
		}

		return exec(archive[:])
	}
}

fetch_lua :: proc() -> bool {
	fmt.printfln("fetching lua %s...", LUA_VERSION)
	if !make_directory("vendor") {
		return false
	}

	tarball :: "vendor/lua-" + LUA_VERSION + ".tar.gz"
	extracted :: "vendor/lua-" + LUA_VERSION
	url :: "https://www.lua.org/ftp/lua-" + LUA_VERSION + ".tar.gz"

	defer os.remove(tarball)
	defer os.remove_all(extracted)

	if !exec({"curl", "-sSfL", "-o", tarball, url}) {
		return false
	}
	if !exec({"tar", "xzf", tarball, "-C", "vendor"}) {
		return false
	}
	if err := os.rename(extracted + "/src", LUA_SRC); err != nil {
		fmt.eprintfln("build: couldn't move lua sources into '%s': %v", LUA_SRC, err)
		return false
	}
	return true
}

odin_command :: proc(verb: string, target: string, debug: bool, out: string) -> bool {
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "odin", verb, target, "-collection:ome=src")
	append(
		&args,
		"-vet",
		"-strict-style",
		"-vet-tabs",
		"-vet-cast",
		"-warnings-as-errors",
		"-disallow-do",
	)

	if debug {
		append(&args, "-debug", "-define:OME_VULKAN_VALIDATION=true")
	} else {
		append(&args, "-o:speed", "-define:OME_VULKAN_VALIDATION=false")
		when ODIN_OS == .Windows {
			append(&args, "-subsystem:windows") // no console window behind the game
		}
	}

	when LUA_FROM_SOURCE {
		if verb != "check" { 	// `odin check` doesn't link and rejects the flag
			append(&args, "-extra-linker-flags:-L" + LUA_LIB_DIR)
		}
	}

	if out != "" {
		append(&args, fmt.tprintf("-out:%s", out))
	}
	return exec(args[:])
}

// Runs the game from its own directory, so its "assets/..." paths resolve.
launch :: proc(exe: string, target: string) -> bool {
	when ODIN_OS == .Darwin {
		// The SDK installs the Vulkan loader into /usr/local/lib, which dlopen doesn't search.
		if os.get_env("SDL_VULKAN_LIBRARY", context.temp_allocator) == "" {
			os.set_env("SDL_VULKAN_LIBRARY", "/usr/local/lib/libvulkan.1.dylib")
		}
	}

	// exe is relative to the repo root, which stops being the cwd once we switch to target.
	absolute_exe, err := os.get_absolute_path(exe, context.temp_allocator)
	if err != nil {
		fmt.eprintfln("build: couldn't resolve '%s': %v", exe, err)
		return false
	}
	return exec({absolute_exe}, working_dir = target)
}

package_release :: proc(target: string) -> bool {
	os.remove_all(RELEASE_DIR)
	os.remove_all(DIST_DIR)
	if !make_directory(RELEASE_DIR) || !make_directory(DIST_DIR) {
		return false
	}

	when ODIN_OS == .Darwin {
		return package_macos(target)
	} else when ODIN_OS == .Windows {
		return package_windows(target)
	} else {
		return package_linux(target)
	}
}

// Copies the target's assets/ into `destination`. Engine shaders live in the repo-root
// assets/ and are compiled into the exe, so they don't ship.
copy_assets :: proc(destination: string, target: string) -> bool {
	source := fmt.tprintf("%s/assets", target)
	if err := os.copy_directory_all(destination, source); err != nil {
		fmt.eprintfln("build: couldn't copy '%s' into '%s': %v", source, destination, err)
		return false
	}
	return true
}

when ODIN_OS == .Darwin {
	// Override with VULKAN_SDK=<sdk>/macOS when the SDK isn't installed system-wide.
	MACOS_VULKAN_LIB_DIR :: "/usr/local/lib"

	MACOS_INFO_PLIST ::
		`<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key>
	<string>` +
		APP_NAME +
		`</string>
	<key>CFBundleIdentifier</key>
	<string>` +
		APP_IDENTIFIER +
		`</string>
	<key>CFBundleName</key>
	<string>` +
		APP_DISPLAY_NAME +
		`</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>` +
		APP_VERSION +
		`</string>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>LSMinimumSystemVersion</key>
	<string>13.0</string>
</dict>
</plist>
`

	// library_path is relative to this file: Resources/vulkan/icd.d -> Contents/Frameworks.
	MACOS_MOLTENVK_ICD :: `{
	"file_format_version": "1.0.0",
	"ICD": {
		"library_path": "../../../Frameworks/libMoltenVK.dylib",
		"api_version": "1.4.0",
		"is_portability_driver": true
	}
}
`

	package_macos :: proc(target: string) -> bool {
		bundle :: RELEASE_DIR + "/" + APP_DISPLAY_NAME + ".app"
		contents :: bundle + "/Contents"
		frameworks :: contents + "/Frameworks"
		resources :: contents + "/Resources"
		icd_dir :: resources + "/vulkan/icd.d"
		macos :: contents + "/MacOS"
		exe :: macos + "/" + APP_NAME

		for dir in ([]string{macos, frameworks, icd_dir}) {
			if !make_directory(dir) {
				return false
			}
		}

		if !odin_command("build", target, debug = false, out = exe) {
			return false
		}

		// The linker records SDL by its absolute Homebrew path. Find it, ship it, retarget it.
		sdl_path, sdl_ok := macos_find_dependency(exe, "libSDL3")
		if !sdl_ok {
			return false
		}
		sdl_name := sdl_path[strings.last_index_byte(sdl_path, '/') + 1:]
		sdl_copy := fmt.tprintf("%s/%s", frameworks, sdl_name)
		sdl_bundled := fmt.tprintf("@executable_path/../Frameworks/%s", sdl_name)

		vulkan_dir := MACOS_VULKAN_LIB_DIR
		if sdk := os.get_env("VULKAN_SDK", context.temp_allocator); sdk != "" {
			vulkan_dir = fmt.tprintf("%s/lib", sdk)
		}
		vulkan_loader := fmt.tprintf("%s/libvulkan.1.dylib", vulkan_dir)
		moltenvk := fmt.tprintf("%s/libMoltenVK.dylib", vulkan_dir)

		// cp -L follows symlinks (libvulkan.1.dylib is one). Homebrew dylibs are read-only,
		// and install_name_tool needs to write SDL, hence the chmod.
		ok :=
			exec({"cp", "-L", sdl_path, sdl_copy}) &&
			exec({"cp", "-L", vulkan_loader, frameworks + "/libvulkan.1.dylib"}) &&
			exec({"cp", "-L", moltenvk, frameworks + "/libMoltenVK.dylib"}) &&
			exec({"chmod", "-R", "u+w", frameworks}) &&
			exec({"install_name_tool", "-change", sdl_path, sdl_bundled, exe}) &&
			exec({"install_name_tool", "-id", sdl_bundled, sdl_copy}) &&
			write_file(contents + "/Info.plist", MACOS_INFO_PLIST) &&
			write_file(icd_dir + "/MoltenVK_icd.json", MACOS_MOLTENVK_ICD) &&
			copy_assets(resources + "/assets", target) &&
			exec({"codesign", "--force", "--deep", "--sign", "-", bundle}) // install_name_tool invalidated the signatures; arm64 refuses unsigned code.
		if !ok {
			return false
		}

		zip :: DIST_DIR + "/" + APP_NAME + "-macos.zip"
		if !exec({"ditto", "-c", "-k", "--keepParent", bundle, zip}) {
			return false
		}
		fmt.printfln("build: packaged %s", zip)
		return true
	}

	// Returns the install path of the first linked dylib whose name contains `name`.
	macos_find_dependency :: proc(exe, name: string) -> (string, bool) {
		output, ok := exec_capture({"otool", "-L", exe})
		if !ok {
			return "", false
		}

		for line in strings.split_lines_iterator(&output) {
			trimmed := strings.trim_space(line)
			if !strings.contains(trimmed, name) {
				continue
			}
			// "<path> (compatibility version …, current version …)"
			end := strings.index(trimmed, " (")
			return end < 0 ? trimmed : trimmed[:end], true
		}

		fmt.eprintfln("build: '%s' doesn't link anything named '%s'", exe, name)
		return "", false
	}
} else when ODIN_OS == .Windows {
	package_windows :: proc(target: string) -> bool {
		dir :: RELEASE_DIR + "/" + APP_NAME
		if !make_directory(dir) {
			return false
		}

		// ODIN_ROOT may or may not end in a separator; Windows accepts the doubled one.
		sdl_dll := fmt.tprintf("%s/vendor/sdl3/SDL3.dll", ODIN_ROOT)
		lua_dll := fmt.tprintf("%s/vendor/lua/5.4/windows/lua54.dll", ODIN_ROOT)

		ok :=
			odin_command("build", target, debug = false, out = dir + "/" + APP_NAME + ".exe") &&
			copy_file(dir + "/SDL3.dll", sdl_dll) &&
			copy_file(dir + "/lua54.dll", lua_dll) &&
			copy_assets(dir + "/assets", target)
		if !ok {
			return false
		}

		// tar (bsdtar) ships with Windows 10 1803+; -a picks the format from the extension.
		zip :: DIST_DIR + "/" + APP_NAME + "-windows.zip"
		if !exec({"tar", "-a", "-c", "-f", zip, "-C", RELEASE_DIR, APP_NAME}) {
			return false
		}
		fmt.printfln("build: packaged %s", zip)
		return true
	}
} else {
	// SDL3 comes from the system package for now; see cl-BUILD.md §4.3.
	package_linux :: proc() -> bool {
		dir :: RELEASE_DIR + "/" + APP_NAME
		if !make_directory(dir) {
			return false
		}

		ok :=
			odin_command("build", debug = false, out = dir + "/" + APP_NAME) &&
			copy_assets(dir + "/assets", target)
		if !ok {
			return false
		}

		archive :: DIST_DIR + "/" + APP_NAME + "-linux.tar.gz"
		if !exec({"tar", "czf", archive, "-C", RELEASE_DIR, APP_NAME}) {
			return false
		}
		fmt.printfln("build: packaged %s", archive)
		return true
	}
}
