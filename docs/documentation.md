## Documentation tools

To read the project guides and generated references, run from the project root:

```sh
nix run .#idr-docs
```

Set `BROWSER` to choose the browser and `BROWSER_ARGS` to pass space-separated
arguments.

To build without opening it:

```sh
nix build .#idr-docs
```

The built documentation is at `result/html/index.html`. The `result/html`
directory is self-contained and can be published as a static site. It includes
the source files that declare documented options, under `sources/`, and the
manuals linked from the inputs page, under `manuals/`.

To leave either out, override the package. Their links then become plain text.

```nix
perSystem = {config, ...}: {
  packages.docs-site = config.packages.idr-docs.override {
    sources = false;
    manuals = false;
  };
};
```

The build turns MathJax off, since it would load from a CDN. Override with
`mathjaxCdn = true` to keep the `book.toml` setting instead.

### Find packages and options

<a id="search-options"></a>

From the project development shell, search package names, descriptions, and
declared main programs, or search option names and descriptions.

```sh
idr-search packages reverse proxy
idr-search packages rg --input nixpkgs --limit 1 --full
idr-search options openssh --class nixos
idr-search options services.openssh.enable --input nixpkgs --exact --json
```

The package catalog includes project packages and automatically discovers
direct flake inputs that provide a compatible Nixpkgs inventory for the shell's
system. Any input name works with `--input`. Option search also includes
supported module providers. Use `--input` with a colon-separated path such as
`idr:nixpkgs` for options from nested inputs and `--class` to choose a module
class. Input aliases share an index. Search counts that index once per module
class and includes its matching input names in the JSON result.
Search reports project packages skipped after a metadata evaluation failure.

Search ranks exact attribute, program, and package names ahead of other
textual matches. Results show the total number of matches. Use `--limit` to
change how many are printed, and `--full` or `--exact` to see metadata such as
package source locations and option defaults, examples, and declarations.

Devshell entry builds the package and option catalogs in the background. By
default search waits for the latest registered catalog, and warns before using
the last successful catalog if the build fails. `--current` requires results
for the calling shell's source and resolved inputs. If another shell has
registered a different snapshot, re-enter the devshell with the inputs you
intend to search.

The package catalog evaluates Nixpkgs in batches of 10,000 attribute paths
when at least 2 GB of memory is available, otherwise 2,500. To choose another
size, set `IDR_SEARCH_BATCH_SIZE` in `.env`. Smaller batches use less memory
and take longer.

Use `--cached` to search the last successful catalog immediately while a
refresh runs. It waits only until the first catalog is built. JSON reports the
catalog's `snapshot` and `system`, its `total` matches, and whether the catalog
is `stale` relative to the calling shell. See the
[offline prerequisites](development-services.md#offline-prerequisites)
to build catalogs without network access.

### List candidates for editor completion

Use `--list` to get all candidate names for the selected inputs and module
classes, one name per line. With `--json`, each result includes its input and
module class where applicable.

```sh
idr-search packages --list --input nixpkgs
idr-search options --list --input nixpkgs --class nixos --json
```

This Emacs example uses your configured completion UI. It needs the project
devshell's environment, either by starting Emacs from the devshell or per
buffer with [envrc.el](https://github.com/purcell/envrc). Until the option
catalog is built, a call waits for it asynchronously. Later calls use the
cached catalog.

```elisp
(defun idr-search-output (&rest args)
  (let ((environment process-environment)
        (path exec-path))
    (with-temp-buffer
      ;; Keep a buffer-local devshell environment, such as envrc.el's.
      (setq-local process-environment environment
                  exec-path path)
      (let ((status (apply #'process-file "idr-search" nil '(t nil) nil args)))
        (unless (equal status 0)
          (user-error "idr-search failed (status %S)" status))
        (buffer-string)))))

(defun idr-complete-nixos-option ()
  "Find a NixOS option and read its documentation."
  (interactive)
  (let* ((root (getenv "IDR_GCROOT"))
         (scope '("options" "--input" "nixpkgs" "--class" "nixos" "--cached")))
    (unless root (user-error "This buffer has no IDR devshell environment"))
    (unless (file-exists-p (expand-file-name "search-option-catalog" root))
      (let ((process (get-process "idr-options")))
        (unless (and process (process-live-p process))
          (make-process :name "idr-options" :buffer "*IDR Index*" :noquery t
                        :command (append (list "idr-search") scope
                                         '("--exact" "services.openssh.enable")))))
      (user-error "Preparing the option index. See *IDR Index*"))
    (let* ((names (split-string
                   (apply #'idr-search-output (append scope '("--list"))) "\n" t))
           (name (completing-read "NixOS option: " names nil t))
           (documentation
            (apply #'idr-search-output (append scope (list "--exact" "--" name)))))
      (with-help-window "*IDR Option*"
        (princ documentation)))))
```

### Complete packages and options in an editor

IDR provides [nixd](https://github.com/nix-community/nixd) in the development
shell. Generate workspace settings for the NixOS machine you are editing.
The settings evaluate that machine's options and packages from Git-tracked
files in the live checkout using its lockfile. Temporary `--override-input`
arguments apply to the shell and its search catalogs.

```sh
idr-search editor example-x86_64-linux
idr-search editor example-x86_64-linux --vscode
```

Replace the example with a machine from your flake. Merge the first command's
output into your editor's language-server settings. For VS Code with the Nix IDE
extension, merge the second command's output into the workspace settings.
Start the editor with nixd on its PATH, for example from the IDR devshell.
See [nixd's editor setup](https://github.com/nix-community/nixd/blob/main/nixd/docs/editor-setup.md)
for Neovim, Emacs, and other editors.

If your settings pass a plain directory path to `builtins.getFlake`, regenerate
them and restart nixd. The old settings could copy ignored files into the
world-readable Nix store. Rotate any exposed [machine keys](key-rotation.md)
and other credentials, including secrets from `.env`.

Configure search, generated HTML documentation, and nixd independently under
`perSystem.idr`. All three are enabled by default.

```nix
perSystem.idr = {
  search.enable = true;
  documentation.enable = false;
  search.nixd.enable = true;
};
```

Set `idr.search.nixd.package` to use a project-specific nixd package.

### Maintain guides and references

The book uses [mdBook](https://rust-lang.github.io/mdBook/). Add guides to
`SUMMARY.md` and configure the book in `book.toml`. Keep regular module guides in
their module folders.

Markdown files and book configuration are included automatically. List other
documentation files or directories relative to the project root:

```nix
perSystem.idr.documentation.assets = [
  "docs/assets"
  "LICENSE"
];
```

List a custom mdBook `theme` directory here as well. In builds and in the
development shell, mdBook finds the programs of `idr.documentation.mdbook.package`,
so a package that also provides preprocessors or renderers makes them usable
from `book.toml`.

Option references are generated from exported modules, such as
`flake.modules.nixos` and `flake.modules.devshell`. Edit descriptions and examples
in the modules' option declarations.

IDR refreshes `docs/generated` on shell entry when the generator changes or the
directory is missing. To regenerate it manually, run from the project root in
the development shell:

```sh
idr-generate-docs
```

### Include generated Markdown

If a package generates Markdown, copy it into the book during the build.
For example, if `packages.mk-api-docs` produces `api.md`, add this to a flake
module:

```nix
_: {
  perSystem = {config, options, ...}: {
    idr.documentation.mk-docs =
      options.idr.documentation.mk-docs.default.overrideAttrs (old: {
        preBuild = (old.preBuild or "") + ''
          mkdir -p docs
          cp ${config.packages.mk-api-docs}/api.md docs/api.md
        '';
      });
  };
}
```

Add `[API](docs/api.md)` to `SUMMARY.md`, then build as usual.

### Document a library

To generate documentation from function comments, add the library to
`idr.documentation.nixdoc.libs`. For example, a module at
`nix/documentation/flake-module.nix` can document `nix/lib/helpers.nix`:

```nix
_: {
  perSystem = {...}: {
    idr.documentation.nixdoc.libs = [
      {
        path = ../lib/helpers.nix;
        prefix = "lib";
      }
    ];
  };
}
```

Use [nixdoc's comment format](https://github.com/nix-community/nixdoc#comment-format)
in the library. The result is written to `docs/generated/lib.md`.

For modules that need extra arguments during documentation generation, set
`perSystem.idr.documentation.specialArgs.nixos`, or the corresponding module
class.

Documentation helpers are enabled by default. Set
`perSystem.idr.documentation.enable = false` to disable them.
