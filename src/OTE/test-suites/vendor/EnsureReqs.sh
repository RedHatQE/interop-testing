#!/bin/bash
# shellcheck disable=SC2155  # vendored verbatim; see vendor/README.md
function EnsureReqs () {
    typeset __shOpt="$(shopt -po errexit nounset xtrace pipefail; shopt -p inherit_errexit)"
    trap 'eval "${__shOpt}"; unset __shOpt; trap - RETURN' RETURN
    set -euxo pipefail; shopt -s inherit_errexit
################################################################################
#   Check and install the required tools.
#
#   Usage:
#       eval "$(
#           typeset -a _fURL=()
#           type -t wget 1>/dev/null && _fURL=(wget -nv -O-) || _fURL=(curl -fsSL)
#           "${_fURL[@]}" \
#       https://<urlAuthToRawContent>/<urlPathToRawContents...>\
#       <repoPaths...>/EnsureReqs.sh
#       )"; EnsureReqs <tools...>
#
#   Supported tools:
#     - jq
#     - yq
#     - uv
#     - bw
#     - chisel
################################################################################
    typeset -a toolArr=("$@"); (($#)) && shift $#

    typeset -a _fURL=()

    type -t wget 1>/dev/null && _fURL=(wget -nv -O) || _fURL=(curl -fsSLo)
    PATH="$(exec 3>&1 1>&2
        typeset binDir="/tmp/bin" toolName=
        mkdir -p "${binDir}"
        while IFS= read -rd '' toolName; do
            case ${toolName} in
              (jq)
                ${toolName} --version || {
                    "${_fURL[@]}" "${binDir}/${toolName}" \
                        "https://github.com/jqlang/${toolName}/releases/latest/download/${toolName}-$(
                            uname -s | tr '[:upper:]' '[:lower:]' | sed 's/darwin/macos/'
                        )-$(
                            uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/'
                        )" &&
                    chmod a+x "${binDir}/${toolName}"
                    "${binDir}/${toolName}" --version
                }
                ;;
              (yq)
                # LOCAL MODIFICATION (pinned, see vendor/README.md in this
                # repository): downloads the pinned v4.44.3 release instead
                # of whatever "latest" points at, and the presence check
                # validates the flavor and major version: the JUnit merge
                # needs mikefarah-yq v4 syntax (eval-all -px -ox, strenv),
                # and a python-yq or a v3 binary on PATH would otherwise
                # pass the check and fail the merge later.
                ${toolName} --version 2>/dev/null | grep -Eq 'mikefarah/yq.*version v[4-9]' || {
                    "${_fURL[@]}" "${binDir}/${toolName}" \
                        "https://github.com/mikefarah/${toolName}/releases/download/v4.44.3/${toolName}_$(
                            uname -s | tr '[:upper:]' '[:lower:]'
                        )_$( 
                            uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/'
                        )" &&
                    {
                        typeset expectedSha=""
                        case "$(uname -s)-$(uname -m)" in
                            Linux-x86_64) expectedSha="a2c097180dd884a8d50c956ee16a9cec070f30a7947cf4ebf87d5f36213e9ed7" ;;
                            Linux-aarch64) expectedSha="0e7e1524f68d91b3ff9b089872d185940ab0fa020a5a9052046ef10547023156" ;;
                            *) echo "unsupported platform for yq checksum verification: $(uname -s) $(uname -m)" >&2; rm -f "${binDir}/${toolName}"; return 1 ;;
                        esac
                        typeset actualSha=""
                        actualSha="$(sha256sum "${binDir}/${toolName}" | awk '{print $1}')"
                        if [[ "${actualSha}" != "${expectedSha}" ]]; then
                            echo "checksum mismatch for yq: expected ${expectedSha}, got ${actualSha}" >&2
                            rm -f "${binDir}/${toolName}"
                            return 1
                        fi
                    } &&
                    chmod a+x "${binDir}/${toolName}" &&
                    "${binDir}/${toolName}" --version || return 1
                }
                ;;
              (uv)
                ${toolName} --version || (
                    typeset uvDir="${binDir}/pkg--${toolName}"
                    {
                        "${_fURL[@]}" - 'https://astral.sh/uv/install.sh' |
                        UV_INSTALL_DIR="${uvDir}" \
                            NO_MODIFY_PATH=1 \
                            sh -s -- --quiet
                    }
                    ln -s "${uvDir}/"uv{,x} "${binDir}/"
                    "${binDir}/${toolName}" --version
                )
                ;;
              (bw)
                ${toolName} --version || (
                    typeset dlFile=/tmp/bw-cli--$$
                    "${_fURL[@]}" "${dlFile}.zip" "https://bitwarden.com/download/?app=cli&platform=$(
                        uname -s | tr '[:upper:]' '[:lower:]' | sed 's/darwin/macos/'
                    )"
                    unzip "${dlFile}.zip" -d "${binDir}"
                    rm -f "${dlFile}.zip"
                    "${binDir}/${toolName}" --version
                )
                ;;
              (chisel)
                # Chisel Secure Tunnel (https://github.com/jpillora/chisel).
                #   Provide a HTTP-over-WebSocket reverse tunnel, to expose
                #   local HTTP Server, in an ingress-less host, to a
                #   client-reachable EndPoint.
                ${toolName} --version || {
                    "${_fURL[@]}" - "$(
                        EnsureReqs jq
                        "${_fURL[@]}" - "https://api.github.com/repos/jpillora/${toolName}/releases/latest" |
                        jq -r \
                            --arg name "${toolName}" \
                            --arg os "$(uname -s | tr '[:upper:]' '[:lower:]')" \
                            --arg cpu "$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/')" \
                            '(.tag_name | ltrimstr("v")) as $tag | .assets[] | select(.name == "\($name)_\($tag)_\($os)_\($cpu).gz").browser_download_url'
                    )" | gunzip -c > "${binDir}/${toolName}"
                    chmod a+x "${binDir}/${toolName}"
                    "${binDir}/${toolName}" --version
                }
                ;;
              (*)   echo "Unsupported tool: ${toolName}" >&2; return 1;;
            esac
        done 0< <(printf '%s\0' "${toolArr[@]}")
        [[ ":${PATH}:" != *":${binDir}:"* ]] && echo "${binDir}:" 1>&3
        true
    )${PATH}"

    true
}
