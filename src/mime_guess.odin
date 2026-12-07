package rift

import "core:strings"

guess_mime_from_extension :: proc(ext: string) -> string {
	lower := strings.to_lower(ext, context.temp_allocator)
	switch lower {
	// Audio
	case "aac":
		return "audio/aac"
	case "aif", "aiff":
		return "audio/aiff"
	case "flac":
		return "audio/flac"
	case "m4a":
		return "audio/mp4"
	case "mid", "midi":
		return "audio/midi"
	case "mp3":
		return "audio/mpeg"
	case "oga", "ogg", "opus", "spx":
		return "audio/ogg"
	case "wav":
		return "audio/wav"
	case "weba":
		return "audio/webm"
	case "wma":
		return "audio/x-ms-wma"

	// Video
	case "avi":
		return "video/x-msvideo"
	case "flv":
		return "video/x-flv"
	case "m4v", "mp4":
		return "video/mp4"
	case "mkv":
		return "video/x-matroska"
	case "mov":
		return "video/quicktime"
	case "mpeg", "mpg":
		return "video/mpeg"
	case "ogv":
		return "video/ogg"
	case "ts":
		return "text/typescript"
	case "webm":
		return "video/webm"
	case "wmv":
		return "video/x-ms-wmv"

	// Image
	case "avif":
		return "image/avif"
	case "bmp":
		return "image/bmp"
	case "gif":
		return "image/gif"
	case "heic":
		return "image/heic"
	case "heif":
		return "image/heif"
	case "ico":
		return "image/vnd.microsoft.icon"
	case "jpeg", "jpg":
		return "image/jpeg"
	case "jxl":
		return "image/jxl"
	case "png":
		return "image/png"
	case "qoi":
		return "image/qoi"
	case "svg":
		return "image/svg+xml"
	case "tif", "tiff":
		return "image/tiff"
	case "webp":
		return "image/webp"

	// Font
	case "otf":
		return "font/otf"
	case "ttf":
		return "font/ttf"
	case "woff":
		return "font/woff"
	case "woff2":
		return "font/woff2"

	// Text & Code
	case "c", "h":
		return "text/x-c"
	case "cc", "cpp", "cxx", "hh", "hpp", "hxx":
		return "text/x-c++"
	case "css":
		return "text/css"
	case "csv":
		return "text/csv"
	case "go":
		return "text/x-go"
	case "htm", "html":
		return "text/html"
	case "ini", "cfg", "conf", "log", "txt":
		return "text/plain"
	case "java":
		return "text/x-java-source"
	case "js", "mjs", "cjs":
		return "text/javascript"
	case "json":
		return "application/json"
	case "jsx":
		return "text/jsx"
	case "kt", "kts":
		return "text/x-kotlin"
	case "lua":
		return "text/x-lua"
	case "md", "markdown":
		return "text/markdown"
	case "odin":
		return "text/x-odin"
	case "py":
		return "text/x-python"
	case "qml":
		return "text/x-qml"
	case "rs":
		return "text/x-rust"
	case "sh", "bash", "zsh":
		return "text/x-shellscript"
	case "toml":
		return "text/x-toml"
	case "tsx":
		return "text/tsx"
	case "xml":
		return "text/xml"
	case "yaml", "yml":
		return "text/yaml"

	// Archives
	case "7z":
		return "application/x-7z-compressed"
	case "apk":
		return "application/vnd.android.package-archive"
	case "bz2":
		return "application/x-bzip2"
	case "deb":
		return "application/vnd.debian.binary-package"
	case "gz", "tgz":
		return "application/gzip"
	case "rar":
		return "application/vnd.rar"
	case "rpm":
		return "application/x-rpm"
	case "tar":
		return "application/x-tar"
	case "xz":
		return "application/x-xz"
	case "zip":
		return "application/zip"
	case "zst":
		return "application/zstd"

	// Documents
	case "doc":
		return "application/msword"
	case "docx":
		return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
	case "epub":
		return "application/epub+zip"
	case "odp":
		return "application/vnd.oasis.opendocument.presentation"
	case "ods":
		return "application/vnd.oasis.opendocument.spreadsheet"
	case "odt":
		return "application/vnd.oasis.opendocument.text"
	case "pdf":
		return "application/pdf"
	case "ppt":
		return "application/vnd.ms-powerpoint"
	case "pptx":
		return "application/vnd.openxmlformats-officedocument.presentationml.presentation"
	case "rtf":
		return "application/rtf"
	case "xls":
		return "application/vnd.ms-excel"
	case "xlsx":
		return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
	}
	return "application/octet-stream"
}
