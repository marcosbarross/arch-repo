# arch-repo

Repositório pessoal unificado de pacotes **Arch Linux (`x86_64` / `any`)**, 100% compilados/empacotados diretamente do código-fonte dos projetos upstream via **GitHub Actions** — sem depender do AUR para compilar na máquina local.

---

## Como funciona

1. **Detecção incremental automática (`nvchecker`)**: a cada 6 horas o workflow consulta diretamente os repositórios upstream configurados em [`nvchecker.toml`](nvchecker.toml) e compara com o estado atual dos `PKGBUILD`s e da GitHub Release `x86_64`.
2. **Build paralelo somente do que mudou**: apenas pacotes novos ou com versão upstream atualizada entram na matriz de build. Cada pacote é compilado isoladamente dentro da imagem oficial `archlinux:base-devel` com `!debug` (sem gerar pacotes `-debug`).
3. **Resolução automática de dependências internas em 2 estágios**:
   - **Estágio 1**: pacotes independentes (`python-clickgen`, `redhat-fonts`, `yay`, `globalprotect-openconnect`, etc.).
   - **Estágio 2**: pacotes que dependem de outro pacote do próprio repositório (`bibata-cursor-theme` -> `python-clickgen`, `sddm-silent-theme` -> `redhat-fonts`).
4. **Resiliência (`fail-fast: false`)**: se um upstream quebrar temporariamente o build de um pacote, todos os outros continuam sendo compilados e publicados normalmente (mantendo a última versão boa do pacote que falhou e emitindo alerta no GitHub Actions).
5. **Publicação no GitHub Releases + Dashboard no GitHub Pages**:
   - Os arquivos `.pkg.tar.zst`, o banco `arch-repo.db` / `arch-repo.files` e o `SHA256SUMS` são publicados na release contínua `x86_64` (limite de 2 GB por arquivo, sem o teto de 1 GB do GitHub Pages).
   - Os `PKGBUILD`s atualizados (nova `pkgver`, `pkgrel` e checksums reais gerados por `updpkgsums`) são commitados automaticamente de volta na `main`.
   - Uma página HTML estática leve (`index.html`) listando todos os pacotes, versões e hashes é publicada opcionalmente no GitHub Pages.

---

## Pacotes incluídos (14 pacotes open-source)

| Pacote | Upstream | Substitui pacote AUR |
|---|---|---|
| `globalprotect-openconnect` | [yuezk/GlobalProtect-openconnect](https://github.com/yuezk/GlobalProtect-openconnect) | `globalprotect-openconnect-git` / repo antigo |
| `yay` | [Jguer/yay](https://github.com/Jguer/yay) | `yay` / `yay-bin` |
| `mongodb-tools` | [mongodb/mongo-tools](https://github.com/mongodb/mongo-tools) | `mongodb-tools-bin` |
| `mongosh` | [mongodb-js/mongosh](https://github.com/mongodb-js/mongosh) | `mongosh-bin` |
| `nchat` | [d99kris/nchat](https://github.com/d99kris/nchat) | `nchat-bin` |
| `gnome-network-displays` | [GNOME/gnome-network-displays](https://gitlab.gnome.org/GNOME/gnome-network-displays) | `gnome-network-displays` |
| `gtk2` | [GNOME/gtk](https://gitlab.gnome.org/GNOME/gtk) | `gtk2` |
| `vagrant` | [hashicorp/vagrant](https://github.com/hashicorp/vagrant) | `vagrant` |
| `debtap` | [helixarch/debtap](https://github.com/helixarch/debtap) | `debtap` |
| `redhat-fonts` | [RedHatOfficial/RedHatFont](https://github.com/RedHatOfficial/RedHatFont) | `redhat-fonts` |
| `sddm-silent-theme` | [uiriansan/SilentSDDM](https://github.com/uiriansan/SilentSDDM) | `sddm-silent-theme` |
| `python-clickgen` | [ful1e5/clickgen](https://github.com/ful1e5/clickgen) | dependência de build do `bibata-cursor-theme` |
| `bibata-cursor-theme` | [ful1e5/Bibata_Cursor](https://github.com/ful1e5/Bibata_Cursor) | `bibata-cursor-theme` |
| `catppuccin-gtk-theme-mocha` | [catppuccin/gtk](https://github.com/catppuccin/gtk) | `catppuccin-gtk-theme-mocha` |

> **Nota sobre pacotes proprietários e `eden-bin`:** pacotes de código fechado (`spotify`, `postman-bin`, `visual-studio-code-bin`, `claude-code`, `antigravity-ide`, `antigravity-cli`) e o emulador `eden-bin` ficaram fora deste repositório propositalmente por não terem código-fonte público ou exigirem recursos acima do runner gratuito.

---

## Configuração inicial no GitHub (uma única vez)

### 1. Criar o repositório público no GitHub e enviar o código

```bash
gh repo create arch-repo --public --source=. --remote=origin --push
```

*(Ou crie manualmente em github.com e configure `git remote add origin git@github.com:<SEU_USUARIO>/arch-repo.git && git push -u origin main`.)*

### 2. (Opcional) Ativar o GitHub Pages para o dashboard de status

No GitHub, acesse **Settings → Pages → Build and deployment → Source** e selecione **GitHub Actions**.
*(Mesmo sem ativar o Pages, o repositório `pacman` no GitHub Releases já funciona normalmente.)*

### 3. Disparar o primeiro build

Vá em **Actions → Build and Publish Arch Repository → Run workflow** e clique em **Run workflow**.

Na primeira execução todos os 14 pacotes serão compilados em paralelo (estágio 1 -> estágio 2) e publicados na release `x86_64`.

---

## Como usar no seu Arch Linux

### 1. Configurar `/etc/pacman.conf`

Substitua o bloco antigo `[globalprotect-openconnect]` no `/etc/pacman.conf` (mantendo **acima** de `[extra]`) por:

```ini
[arch-repo]
SigLevel = Optional TrustAll
Server = https://github.com/marcosbarross/arch-repo/releases/download/$arch
```

### 2. Sincronizar e migrar os pacotes

```bash
sudo pacman -Syu
```

Para trocar os antigos pacotes `-bin` pelas versões compiladas do source e remover pacotes `-debug` antigos:

```bash
sudo pacman -Syu mongodb-tools mongosh nchat
sudo pacman -Rns gnome-network-displays-debug mongosh-bin-debug nchat-bin-debug yay-debug 2>/dev/null || true
```

A partir daí, qualquer `sudo pacman -Syu` manterá todos os 14 pacotes atualizados automaticamente!

---

## Operações do dia a dia

### Rebuild sob demanda (ex.: soname bump do Arch)

Vá em **Actions → Build and Publish Arch Repository → Run workflow**:
- `packages`: informe um ou mais pacotes separados por vírgula (ex.: `globalprotect-openconnect,nchat`) ou deixe vazio para todos.
- `force_rebuild`: marque `true` para incrementar o `pkgrel` e forçar rebuild.
- `skip_upstream_check`: marque `true` se quiser rebuildar exatamente a versão já definida no `PKGBUILD`.

### Adicionar um novo pacote

1. Crie `packages/<nome>/PKGBUILD` (com `options=('!debug')`).
2. Adicione a seção `[<nome>]` correspondente em [`nvchecker.toml`](nvchecker.toml).
3. Valide localmente com `./scripts/validate-local.sh`.
4. Faça commit e push na `main` — o próximo agendamento (ou `Run workflow`) compilará apenas o pacote novo e o adicionará ao banco `arch-repo.db`.

---

## (Opcional) Assinatura GPG

Por padrão o repositório usa HTTPS do GitHub com `SigLevel = Optional TrustAll`. Para ativar assinatura GPG criptográfica dos pacotes e do banco `.db`:

1. Gere uma chave GPG dedicada ao CI (`gpg --full-generate-key`).
2. Cadastre em **Settings → Secrets and variables → Actions**:
   - `GPG_PRIVATE_KEY`: saída de `gpg --armor --export-secret-keys <KEY_ID>`
   - `GPG_PASSPHRASE`: senha da chave (se houver)
3. Na sua máquina Arch, importe e confie na chave publicada na release:
   ```bash
   curl -fsSL https://github.com/marcosbarross/arch-repo/releases/download/x86_64/pubkey.asc | sudo pacman-key --add -
   sudo pacman-key --lsign-key <KEY_FINGERPRINT>
   ```
4. Altere no `/etc/pacman.conf`:
   ```ini
   SigLevel = Required DatabaseOptional
   ```

---

## Estrutura do projeto

- [`nvchecker.toml`](nvchecker.toml): configuração unificada de rastreamento de versões upstream.
- [`packages/`](packages/): receitas (`PKGBUILD`, hooks, patches e `.install`) de cada pacote.
- [`scripts/detect-updates.py`](scripts/detect-updates.py): calcula o plano incremental em 2 estágios.
- [`scripts/build-package.sh`](scripts/build-package.sh): compila um pacote isolado em `archlinux:base-devel`.
- [`scripts/publish-repo.sh`](scripts/publish-repo.sh): gera o banco `pacman`, assinaturas GPG, `SHA256SUMS` e `index.html`.
- [`scripts/validate-local.sh`](scripts/validate-local.sh): validação local de sintaxe, `namcap` e `nvchecker`.
- [`.github/workflows/build-repo.yml`](.github/workflows/build-repo.yml): pipeline principal do GitHub Actions.
