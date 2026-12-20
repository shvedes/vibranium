#include "protectednames.h"

namespace {

struct ExactNames {
    const char *reason;
    std::initializer_list<const char *> names;
};

const ExactNames kExact[] = {
    { "version control metadata", {
        ".git", ".gitignore", ".gitattributes", ".gitmodules", ".gitconfig",
        ".gitkeep", ".gitmessage", ".svn", ".hg", ".hgignore", ".hgrc",
        ".bzr", ".pijul", ".jj",
    } },
    { "shell configuration", {
        ".bashrc", ".bash_profile", ".bash_login", ".bash_logout",
        ".bash_history", ".zshrc", ".zshenv", ".zprofile", ".zlogin",
        ".zlogout", ".zsh_history", ".profile", ".kshrc", ".cshrc",
        ".tcshrc", ".inputrc", ".xprofile", ".xinitrc", ".Xresources",
        ".xresources", ".tmux.conf", ".screenrc", ".dir_colors",
    } },
    { "editor or IDE configuration", {
        ".editorconfig", ".vscode", ".idea", ".vimrc", ".gvimrc", ".viminfo",
        ".nanorc", ".emacs", ".spacemacs", ".spacemacs.d", ".sublime-project",
        ".sublime-workspace", ".fleet", ".zed", ".obsidian",
    } },
    { "build system configuration", {
        "Makefile", "makefile", "GNUmakefile", "CMakeLists.txt", "meson.build",
        "meson_options.txt", "BUILD", "BUILD.bazel", "WORKSPACE",
        "WORKSPACE.bazel", "MODULE.bazel", "WORKSPACE.bzlmod", ".bazelrc",
        ".bazelversion", "configure", "configure.ac", "Makefile.am",
        "Makefile.in", "SConstruct", "SConscript", "Rakefile", "build.ninja",
        "build.gradle", "build.gradle.kts", "settings.gradle",
        "settings.gradle.kts", "gradle.properties", "gradlew", "gradlew.bat",
        "pom.xml", ".mvn", "Justfile", "justfile", "Taskfile.yml",
        "Taskfile.yaml", "Directory.Build.props", "global.json", "NuGet.config",
        "Package.swift", "Podfile", "Podfile.lock", "Cartfile", "PKGBUILD",
        ".SRCINFO", "snapcraft.yaml", "flake.nix", "flake.lock", "default.nix",
        "shell.nix", "debian",
    } },
    { "package manifest or lockfile", {
        "package.json", "package-lock.json", "npm-shrinkwrap.json",
        "yarn.lock", "pnpm-lock.yaml", "pnpm-workspace.yaml", ".npmrc",
        ".yarnrc", ".yarnrc.yml", "bun.lock", "bun.lockb", "Cargo.toml",
        "Cargo.lock", "rust-toolchain", "rust-toolchain.toml", "pyproject.toml",
        "setup.py", "setup.cfg", "Pipfile", "Pipfile.lock", "poetry.lock",
        "uv.lock", "tox.ini", "MANIFEST.in", "go.mod", "go.sum", "go.work",
        "go.work.sum", "composer.json", "composer.lock", "Gemfile",
        "Gemfile.lock", "phpunit.xml", "phpunit.xml.dist", "mypy.ini",
        "pytest.ini", ".python-version", ".ruby-version", ".node-version",
        ".nvmrc", ".tool-versions",
    } },
    { "environment file", {
        ".env", ".envrc", ".direnv", "environment.yml", "environment.yaml",
    } },
    { "CI/CD configuration", {
        ".github", ".gitlab", ".gitlab-ci.yml", ".travis.yml", ".circleci",
        "Jenkinsfile", "azure-pipelines.yml", ".drone.yml", "appveyor.yml",
        ".woodpecker.yml", ".woodpecker.yaml", "bitbucket-pipelines.yml",
        ".buildkite", "cloudbuild.yaml", "cloudbuild.yml", ".gitlab-ci.yaml",
    } },
    { "container or infrastructure configuration", {
        "Dockerfile", "Containerfile", ".dockerignore", "docker-compose.yml",
        "docker-compose.yaml", "compose.yml", "compose.yaml",
        "compose.override.yml", "compose.override.yaml", "container-compose.yml",
        "container-compose.yaml", "Chart.yaml", "values.yaml", "values.yml",
        "kustomization.yaml", "kustomization.yml", "skaffold.yaml",
        "skaffold.yml", "serverless.yml", "serverless.yaml", "fly.toml",
        "Procfile", "app.yaml", "app.yml", "vercel.json", "netlify.toml",
        "wrangler.toml", "ansible.cfg", "Pulumi.yaml", ".terraform",
        ".terraform.lock.hcl", "terraform.tfstate", "terraform.tfstate.backup",
        ".devcontainer", ".husky", ".changeset", ".docker", ".kube",
    } },
    { "security configuration", {
        ".ssh", ".gnupg", ".aws", ".azure", ".password-store", ".netrc",
        ".git-credentials", ".pypirc", ".pgpass", ".htpasswd", ".htaccess",
        ".authinfo", "authorized_keys", "known_hosts", "id_rsa", "id_dsa",
        "id_ecdsa", "id_ed25519",
    } },
    // KDE's per-folder view metadata. Renaming or replacing it silently
    // changes how the folder is displayed, so it is never a rename candidate.
    { "desktop folder metadata", {
        ".directory",
    } },
    { "project metadata", {
        "README", "LICENSE", "COPYING", "NOTICE", "CHANGELOG", "CHANGES",
        "HISTORY", "CONTRIBUTING", "CODE_OF_CONDUCT", "SECURITY", "AUTHORS",
        "CONTRIBUTORS", "MAINTAINERS", "GOVERNANCE", "SUPPORT", "CITATION",
        "CODEOWNERS", ".mailmap", ".pre-commit-config.yaml", ".clang-format",
        ".clang-tidy", ".clangd", ".doxygen", "Doxyfile", "mkdocs.yml",
        ".readthedocs.yaml", ".readthedocs.yml", "readthedocs.yml",
        "CITATION.cff", "FUNDING.yml", "CITATION.bib",
    } },
};

bool startsWithAny(const QByteArray &name, std::initializer_list<const char *> prefixes,
                   const char *reason, QString *out)
{
    for (const char *prefix : prefixes) {
        if (name.startsWith(prefix)) {
            *out = QString::fromLatin1(reason);
            return true;
        }
    }
    return false;
}

bool endsWithAny(const QByteArray &name, std::initializer_list<const char *> suffixes,
                 const char *reason, QString *out)
{
    for (const char *suffix : suffixes) {
        if (name.endsWith(suffix)) {
            *out = QString::fromLatin1(reason);
            return true;
        }
    }
    return false;
}

} // namespace

QString protectionReason(const QByteArray &name, bool directory)
{
    if (name.isEmpty() || name == "." || name == ".." || name.contains('/'))
        return {};

    for (const ExactNames &group : kExact) {
        for (const char *candidate : group.names) {
            const QByteArray value(candidate);
            const bool isDirectoryName = value.startsWith('.')
                && (value == ".git" || value == ".svn" || value == ".hg"
                    || value == ".bzr" || value == ".pijul" || value == ".jj"
                    || value == ".vscode" || value == ".idea"
                    || value == ".spacemacs.d" || value == ".fleet"
                    || value == ".zed" || value == ".obsidian"
                    || value == ".github" || value == ".gitlab"
                    || value == ".circleci" || value == ".buildkite"
                    || value == ".ssh" || value == ".gnupg" || value == ".aws"
                    || value == ".azure" || value == ".password-store"
                    || value == ".terraform" || value == ".devcontainer"
                    || value == ".husky" || value == ".changeset"
                    || value == ".docker" || value == ".kube" || value == ".direnv"
                    || value == ".mvn" || value == "debian");
            if (directory != isDirectoryName)
                continue;
            if (name == value)
                return QString::fromLatin1(group.reason);
        }
    }

    if (directory)
        return {};

    QString reason;
    if (name == QLatin1String(".env") || name.startsWith(".env.")) {
        reason = QStringLiteral("environment file");
        return reason;
    }
    if (startsWithAny(name, { "Dockerfile.", "Containerfile." },
                      "container configuration", &reason))
        return reason;
    if (name.startsWith("docker-compose.") || name.startsWith("compose.")) {
        if (endsWithAny(name, { ".yml", ".yaml" }, "container configuration", &reason))
            return reason;
    }
    if (endsWithAny(name, { ".tfstate", ".tfstate.backup", ".tfvars" },
                    "infrastructure configuration", &reason))
        return reason;
    if (name.startsWith("requirements") && name.endsWith(".txt")) {
        reason = QStringLiteral("package manifest or lockfile");
        return reason;
    }
    if (startsWithAny(name, {
            ".eslintrc", ".prettierrc", ".stylelintrc", ".babelrc", ".swcrc",
            "tsconfig.", "vite.config.", "webpack.config.", "rollup.config.",
            "next.config.", "nuxt.config.", "svelte.config.", "astro.config.",
            "tailwind.config.", "postcss.config.", "playwright.config.",
            "vitest.config.", "jest.config.", "eslint.config.",
            "eslint.config.", "drizzle.config.", "prisma.config.",
        }, "tooling configuration", &reason))
        return reason;
    if (endsWithAny(name, { ".sln", ".csproj", ".fsproj", ".vbproj",
                            ".xcodeproj", ".xcworkspace", ".podspec" },
                    "build system configuration", &reason))
        return reason;

    // Project metadata carries a small, established lower-case family.
    static const char *const metadata[] = {
        "readme", "license", "copying", "notice", "changelog", "changes",
        "contributing", "code_of_conduct", "security", "authors", "contributors",
        "maintainers", "governance", "support", "citation",
    };
    for (const char *base : metadata) {
        const QByteArray prefix(base);
        if (name == prefix || name.startsWith(prefix + '.')
            || name == prefix.toUpper()
            || name.startsWith(prefix.toUpper() + '.')) {
            if (name != "changes" && name != "security" && name != "support"
                && name != "authors" && name != "contributors"
                && name != "maintainers" && name != "governance"
                && name != "citation")
                return QStringLiteral("project metadata");
        }
    }
    return {};
}
