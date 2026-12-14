#!/usr/bin/env ruby
# Writes the THIRD_PARTY_NOTICES file of every binary this repository ships, from the dependency
# tree that goes into it: the copyright notices and license texts that MIT, BSD, Apache and the other
# licenses of its dependencies require to travel with the binary. third_party_notices.json at the
# repository root lists the binaries, and the licenses they may contain.
#
#   ruby <this file>            # rewrite every notices file
#   ruby <this file> --check    # fail if a notices file differs from its dependency tree
#
# A dependency whose license isn't on the list, that has no license file, or whose license can't be
# told fails both: it needs a decision, recorded as an exception in third_party_notices.json, before
# it ships. Go binaries are read with go-licenses and Rust ones with cargo-about, at the versions
# below, for every platform each one is released for: a dependency of one platform counts.
#
# The same file runs in the legacy Terraform provider repositories; keep the copies the same.
require "fileutils"
require "json"
require "open3"
require "optparse"
require "tmpdir"

module ThirdPartyNotices
  GO_LICENSES = "github.com/google/go-licenses/v2@v2.0.1"
  CARGO_ABOUT = "0.8.4"
  ROOT = File.expand_path("..", __dir__)
  SELF = File.join(File.basename(__dir__), File.basename(__FILE__))
  RULE = "-" * 80

  # One line per (package, license) go-licenses finds, as JSON.
  GO_TEMPLATE = <<~'TMPL'
    {{ range . }}{"name": {{ printf "%q" .Name }}, "version": {{ printf "%q" .Version }}, "license": {{ printf "%q" .LicenseName }}, "path": {{ printf "%q" .LicensePath }}, "url": {{ printf "%q" .LicenseURL }}}
    {{ end }}
  TMPL

  RUST_STD = <<~TEXT
    Copyright (c) The Rust Project Contributors

    Permission is hereby granted, free of charge, to any
    person obtaining a copy of this software and associated
    documentation files (the "Software"), to deal in the
    Software without restriction, including without
    limitation the rights to use, copy, modify, merge,
    publish, distribute, sublicense, and/or sell copies of
    the Software, and to permit persons to whom the Software
    is furnished to do so, subject to the following
    conditions:

    The above copyright notice and this permission notice
    shall be included in all copies or substantial portions
    of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF
    ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED
    TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
    PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT
    SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY
    CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION
    OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR
    IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
    DEALINGS IN THE SOFTWARE.
  TEXT

  MIT_TEMPLATE = <<~TEXT
    %<copyright>s

    Permission is hereby granted, free of charge, to any person obtaining a copy
    of this software and associated documentation files (the "Software"), to deal
    in the Software without restriction, including without limitation the rights
    to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
    copies of the Software, and to permit persons to whom the Software is
    furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all
    copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
    IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
    FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
    LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
    OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
    SOFTWARE.
  TEXT

  # A package in a notices file: what it is, where its source is, and the texts it requires.
  Package = Struct.new(:name, :version, :license, :source, :text, :notice, :authors, keyword_init: true)

  class Failure < StandardError; end

  def self.capture(env, *command, chdir:)
    out, err, status = Open3.capture3(env, *command, chdir: chdir)
    raise Failure, "#{command.join(' ')} failed in #{chdir}:\n#{err}#{out}" unless status.success?
    out
  end

  def self.config
    JSON.parse(File.read(File.join(ROOT, "third_party_notices.json")))
  end

  # NOTICE files sit beside the license, and Apache-2.0 section 4(d) requires passing them on.
  def self.notice_in(dir)
    return nil unless dir && File.directory?(dir)
    files = Dir.children(dir).select { |name| name.match?(/\ANOTICE(\.(txt|md))?\z/i) }.sort
    texts = files.map { |name| File.read(File.join(dir, name)).strip }.reject(&:empty?)
    texts.empty? ? nil : texts.join("\n\n")
  end

  def self.tool(name)
    path = ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).map { File.join(_1, name) }.find { File.executable?(_1) }
    gobin = File.join(capture({}, "go", "env", "GOPATH", chdir: ROOT).strip, "bin", name) if name == "go-licenses"
    path ||= gobin if gobin && File.executable?(gobin)
    path ||= File.join(Dir.home, ".cargo", "bin", name) if File.executable?(File.join(Dir.home, ".cargo", "bin", name))
    return path if path
    install = name == "go-licenses" ? "go install #{GO_LICENSES}" : "cargo install --locked cargo-about --version #{CARGO_ABOUT}"
    raise Failure, "#{name} is not installed: #{install}"
  end

  def self.check_version(name, path)
    if name == "go-licenses"
      info = capture({}, "go", "version", "-m", path, chdir: ROOT)
      want = GO_LICENSES.split("@").last
      raise Failure, "go-licenses must be #{want}: go install #{GO_LICENSES}" unless info.match?(/^\s+mod\s+github\.com\/google\/go-licenses\/v2\s+#{Regexp.escape(want)}\s/)
    else
      version = capture({}, path, "about", "--version", chdir: ROOT)
      raise Failure, "cargo-about must be #{CARGO_ABOUT}: cargo install --locked cargo-about --version #{CARGO_ABOUT}" unless version.include?(CARGO_ABOUT)
    end
  end

  def self.go_packages(output, declared)
    declared.each_value { |entry| raise Failure, "a stated license must be MIT: #{entry}" unless entry["license"] == "MIT" }
    dir = File.join(ROOT, output.fetch("go"))
    licenses = tool("go-licenses")
    check_version("go-licenses", licenses)
    # The module itself, and modules replaced by a directory of this repository, are ours.
    modules = capture({}, "go", "list", "-m", "-json", "all", chdir: dir)
    ours = modules.split(/(?<=\n})\n/).map { JSON.parse(_1) }.filter_map do |mod|
      mod["Path"] if mod["Main"] || mod.dig("Replace", "Path")&.start_with?(".")
    end
    packages = {}
    unlicensed = []
    Dir.mktmpdir do |tmp|
      template = File.join(tmp, "notices.tmpl")
      File.write(template, GO_TEMPLATE)
      output.fetch("platforms").each do |platform|
        goos, goarch = platform.split("/")
        cgo = goarch.end_with?("+cgo")
        env = { "GOOS" => goos, "GOARCH" => goarch.delete_suffix("+cgo"), "CGO_ENABLED" => cgo ? "1" : "0", "GOFLAGS" => "-mod=readonly" }
        args = [licenses, "report", *output.fetch("packages"), "--template", template, *ours.flat_map { ["--ignore", _1] }]
        capture(env, *args, chdir: dir).each_line do |line|
          next if line.strip.empty?
          row = JSON.parse(line)
          if row["path"].empty? || row["path"] == "Unknown" || !File.file?(row["path"])
            # A package with no license file is shipped only under a license its authors state
            # elsewhere (a README), recorded in third_party_notices.json with where it says so.
            if (stated = declared[row["name"]])
              packages[[row["name"], stated.fetch("license")]] ||= Package.new(
                name: row["name"], version: row["version"], license: stated.fetch("license"),
                source: "https://pkg.go.dev/#{row['name']}@#{row['version']}",
                text: format(MIT_TEMPLATE, copyright: stated.fetch("copyright"))
              )
            else
              unlicensed << "  #{row['name']} #{row['version']} (#{platform})"
            end
            next
          end
          key = [row["name"], row["license"]]
          next if packages.key?(key)
          license_dir = File.dirname(row["path"])
          packages[key] = Package.new(
            name: row["name"], version: row["version"], license: row["license"],
            source: "https://pkg.go.dev/#{row['name']}#{row['version'].empty? ? '' : "@#{row['version']}"}",
            text: File.read(row["path"]), notice: notice_in(license_dir)
          )
        end
      end
    end
    unless unlicensed.empty?
      raise Failure, "#{output.fetch('title')} includes dependencies with no license file go-licenses can read:\n#{unlicensed.uniq.join("\n")}"
    end
    goroot = capture({}, "go", "env", "GOROOT", chdir: dir).strip
    packages[["Go standard library", "BSD-3-Clause"]] = Package.new(
      name: "Go standard library and runtime", version: "", license: "BSD-3-Clause",
      source: "https://go.dev/dl/", text: File.read(File.join(goroot, "LICENSE"))
    )
    packages.values
  end

  def self.rust_packages(output, allowed, exceptions)
    dir = File.join(ROOT, output.fetch("cargo"))
    about = tool("cargo-about")
    check_version("cargo-about", about)
    Dir.mktmpdir do |tmp|
      toml = +""
      toml << "accepted = #{JSON.generate(allowed)}\n"
      toml << "targets = #{JSON.generate(output.fetch("targets"))}\n"
      toml << "ignore-build-dependencies = true\nignore-dev-dependencies = true\nno-clearly-defined = true\n"
      exceptions.each { |name, license| toml << "\n[#{JSON.generate(name)}]\naccepted = #{JSON.generate([license])}\n" }
      File.write(File.join(tmp, "about.toml"), toml)
      # Offline after the fetch, so the file comes out the same wherever it runs.
      capture({}, "cargo", "fetch", "--locked", chdir: dir)
      json = capture({}, about, "about", "generate", "--frozen", "--format", "json", "--config", File.join(tmp, "about.toml"), chdir: dir)
      data = JSON.parse(json)
      crates = data.fetch("crates").to_h { |c| [c.dig("package", "id"), c.fetch("package")] }
      own = File.realpath(dir)
      packages = data.fetch("licenses").flat_map do |license|
        license.fetch("used_by").filter_map do |use|
          crate = crates.fetch(use.dig("crate", "id")) { use.fetch("crate") }
          next if File.dirname(File.realpath(crate.fetch("manifest_path"))) == own
          Package.new(
            name: crate.fetch("name"), version: crate.fetch("version"), license: license.fetch("id"),
            source: "https://crates.io/crates/#{crate.fetch('name')}/#{crate.fetch('version')}",
            text: license.fetch("text"), notice: notice_in(File.dirname(crate.fetch("manifest_path"))),
            authors: crate.fetch("authors", [])
          )
        end
      end
      packages << Package.new(name: "Rust standard library", version: "", license: "MIT", source: "https://github.com/rust-lang/rust", text: RUST_STD)
      packages.uniq { [_1.name, _1.version, _1.license] }
    end
  end

  def self.check_licenses(title, packages, allowed, exceptions)
    bad = packages.reject do |pkg|
      allowed.include?(pkg.license) || exceptions[pkg.name] == pkg.license ||
        exceptions.any? { |prefix, license| prefix.end_with?("/") && pkg.name.start_with?(prefix) && license == pkg.license }
    end
    return if bad.empty?
    list = bad.map { "  #{_1.name} #{_1.version}: #{_1.license}" }.join("\n")
    raise Failure, "#{title} includes dependencies whose license isn't allowed (third_party_notices.json):\n#{list}"
  end

  def self.render(title, packages)
    packages = packages.sort_by { [_1.name.downcase, _1.version, _1.license] }
    out = +"THIRD-PARTY SOFTWARE NOTICES\n#{title}\n\n"
    out << "The #{title} includes the open source software listed below, each under its own license. " \
           "The copyright notices and license texts those licenses require follow the list.\n"
    copyleft = packages.select { _1.license.start_with?("MPL-") }
    unless copyleft.empty?
      out << "\nThe software listed under the Mozilla Public License 2.0 is included unmodified. " \
             "Get the source code of each from the Source address listed with it.\n"
    end
    out << "\n#{RULE}\nSOFTWARE INCLUDED\n#{RULE}\n\n"
    packages.group_by { [_1.name, _1.version] }.each_value do |rows|
      pkg = rows.first
      out << [pkg.name, pkg.version].reject(&:empty?).join(" ") << "\n"
      out << "  License: #{rows.map(&:license).uniq.sort.join(', ')}\n  Source: #{pkg.source}\n"
      out << "  Authors: #{pkg.authors.join(', ')}\n" unless pkg.authors.to_a.empty?
    end
    # One license file can hold several licenses (a project's own and those of code it copied in).
    # Texts that differ only in their copyright lines share one copy, with each package's copyright
    # lines listed above it: most files repeat the same MIT, Apache or MPL text under another holder.
    groups = packages.group_by { [split_copyright(_1.text).last, _1.notice && normalize(_1.notice)] }
    out << "\n#{RULE}\nLICENSE TEXTS\n#{RULE}\n"
    groups.sort_by { |_, pkgs| [pkgs.map(&:license).uniq.sort.join(", "), pkgs.first.name.downcase] }.each do |(text, notice), pkgs|
      out << "\n#{'=' * 80}\n#{pkgs.map(&:license).uniq.sort.join(', ')}, used by:\n"
      pkgs.group_by { [_1.name, _1.version].reject(&:empty?).join(" ") }.each do |name, rows|
        out << "  " << name << "\n"
        rows.flat_map { split_copyright(_1.text).first }.uniq.each { out << "    " << _1 << "\n" }
      end
      out << "\n#{text}\n"
      out << "\nNOTICE:\n\n#{notice}\n" if notice
    end
    out
  end

  # A copyright line opens with "Copyright" and a holder or year, or with a copyright sign. The
  # Apache appendix's "Copyright [yyyy] [name of copyright owner]" template stays in the text.
  COPYRIGHT_LINE = /\A(?:Copyright\s+(?:\(c\)|\(C\)|©|\d|[A-Z])|\(c\)\s*\d|©\s*\d|All rights reserved\.?\z)/

  # A license's own title, which may come before its copyright lines ("MIT License").
  TITLE_LINE = /\A(?:The )?[\w .()-]{0,40}License[\w .(),-]{0,30}\z/

  # [copyright lines, the license text without them]. Only the copyright block that opens the file
  # (after an optional title) is lifted: a later one belongs to the section it heads, such as the
  # license of code a project copied in, and stays there.
  def self.split_copyright(text)
    lines = normalize(text).lines(chomp: true)
    title = lines.index { !_1.strip.empty? }
    start = title && TITLE_LINE.match?(lines[title].strip) && !COPYRIGHT_LINE.match?(lines[title].strip) ? title + 1 : 0
    stop = start
    stop += 1 while stop < lines.size && (lines[stop].strip.empty? || COPYRIGHT_LINE.match?(lines[stop].strip))
    copyright = lines[start...stop].map(&:strip).reject(&:empty?)
    rest = lines[0...start] + [""] + lines[stop..]
    [copyright, rest.join("\n").gsub(/\n{3,}/, "\n\n").strip]
  end

  def self.normalize(text)
    text.encode("UTF-8", invalid: :replace, undef: :replace).gsub("\r\n", "\n").gsub(/[ \t]+$/, "").strip
  end

  def self.generate(output, allowed, exceptions)
    packages = output.key?("go") ? go_packages(output, config.fetch("stated", {})) : rust_packages(output, allowed, exceptions)
    # Code linked in that no package manager lists, such as the C library a static build carries.
    output.fetch("extra", []).each do |extra|
      packages << Package.new(name: extra.fetch("name"), version: "", license: extra.fetch("license"),
                              source: extra.fetch("source"), text: File.read(File.join(ROOT, extra.fetch("file"))))
    end
    check_licenses(output.fetch("title"), packages, allowed, exceptions)
    render(output.fetch("title"), packages)
  end

  def self.run(check:, only: nil)
    cfg = config
    allowed = cfg.fetch("allowed")
    exceptions = cfg.fetch("exceptions", {}).transform_values { _1.fetch("license") }
    outputs = cfg.fetch("outputs")
    outputs = outputs.select { only.include?(_1.fetch("file")) } if only
    stale = []
    outputs.each do |output|
      path = File.join(ROOT, output.fetch("file"))
      text = generate(output, allowed, exceptions)
      if check
        stale << output.fetch("file") unless File.exist?(path) && File.read(path) == text
      else
        File.write(path, text)
        puts "Wrote #{output.fetch('file')}"
      end
    end
    return if stale.empty?
    raise Failure, "Out of date with the dependency tree: #{stale.join(', ')}. Run: ruby #{SELF}"
  end
end

if $PROGRAM_NAME == __FILE__
  options = { check: false }
  OptionParser.new do |opts|
    opts.banner = "Usage: ruby #{ThirdPartyNotices::SELF} [--check] [--only FILE ...]"
    opts.on("--check", "Fail if a notices file differs from its dependency tree; write nothing") { options[:check] = true }
    opts.on("--only FILE", "Only this notices file (repeatable)") { (options[:only] ||= []) << _1 }
  end.parse!
  begin
    ThirdPartyNotices.run(**options)
  rescue ThirdPartyNotices::Failure => error
    warn error.message
    exit 1
  end
end
