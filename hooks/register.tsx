import type { EngineInterface, Register } from 'claude-code'

// /acc                       menu: trocar de conta, compartilhar um grupo, ver grupos
// /acc <número|perfil>       troca o app para essa conta (fecha e reabre o app)
// /acc share [grupo] [conta] escolhe onde um grupo da barra lateral fica (menu no que faltar)
// /acc parar <grupo>         para de compartilhar esse grupo
// /acc grupos                mostra o que é compartilhado
// /acc aplicar               aplica o compartilhamento na conta atual (fecha e reabre o app)
// /acc salvar <perfil>       salva a conta em que o app está agora
// /acc sair                  volta para a tela de login SEM fazer logout
//
// Tudo é feito pelo bin/cdswap.ps1 deste plugin. O que fecha o app roda com -Detach,
// num processo que sobrevive ao app fechar.

const NAME = /^[A-Za-z0-9._-]+$/

const HELP = [
  'Comandos do /acc:',
  '  /acc                       menu: trocar de conta, compartilhar um grupo, ver grupos',
  '  /acc <número|perfil>       troca de conta (o app fecha e reabre)',
  '  /acc share                 escolhe um grupo e onde ele fica (menu)',
  '  /acc share <grupo> <conta> o grupo fica só nessa conta e sai das outras',
  '  /acc share <grupo> todas   o grupo fica em todas as contas, nos dois sentidos',
  '  /acc parar <grupo>         para de compartilhar esse grupo',
  '  /acc grupos                mostra o que é compartilhado',
  '  /acc aplicar               aplica o compartilhamento agora, sem trocar de conta',
  '  /acc salvar <perfil>       salva a conta em que o app está agora',
  '  /acc sair                  vai para a tela de login sem fazer logout',
  '',
  'Primeira vez:',
  '  1. /acc salvar pessoal      (com a primeira conta logada)',
  '  2. /acc sair                (NUNCA use o "Log out" do app numa conta salva)',
  '  3. entre com a outra conta no app (no navegador, escolha "Usar outra conta")',
  '  4. /acc salvar trabalho',
  'Depois: /acc (menu), ou /acc 1, /acc 2',
].join('\n')

const CLOSES = 'O app vai fechar em instantes e reabrir. Se algo der errado, veja ~\\.claude-desktop-swap\\last-run.log.'
const MORE = 'Mais grupos…'

function cdswap($: EngineInterface, args: string[]) {
  const script = `${$.plugin.root}\\bin\\cdswap.ps1`
  return $.process.run(
    ['powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', script, ...args],
    { timeoutMs: 60_000 },
  )
}

function clean(text: string) {
  return text.replace(/\x1b\[[0-9;]*m/g, '').trim()
}

type Profile = { name: string; isActive: boolean; num: string }

// linhas do "cdswap list":  " * pessoal          saved 2026-12-01 14:51  -> cswap 1"
function parseList(stdout: string): Profile[] {
  const out: Profile[] = []
  for (const line of stdout.split(/\r?\n/)) {
    const m = /^ ([ *]) (\S+)\s+saved .*?(?:-> cswap (\S+))?\s*$/.exec(line)
    if (m && m[2]) out.push({ name: m[2], isActive: m[1] === '*', num: m[3] ?? String(out.length + 1) })
  }
  return out
}

function listing(profiles: Profile[]) {
  const rows = profiles.map(
    p => `${p.isActive ? '→' : '  '} ${p.num}  ${p.name}${p.isActive ? '  (atual)' : ''}`,
  )
  return `${rows.join('\n')}\n\nUse /acc para abrir o menu, ou /acc <número> para trocar. /acc ajuda mostra todos os comandos.`
}

type Groups = { profile: string | null; groups: string[]; share: Record<string, string> }

async function readGroups($: EngineInterface): Promise<Groups | null> {
  const r = await cdswap($, ['groups', '-Json'])
  if (r.exitCode !== 0) return null
  const line = r.stdout.trim().split(/\r?\n/).pop() ?? ''
  try {
    const g = JSON.parse(line) as Groups
    return { profile: g.profile ?? null, groups: g.groups ?? [], share: g.share ?? {} }
  } catch {
    return null
  }
}

function shareOf(g: Groups, group: string): string | undefined {
  const k = Object.keys(g.share).find(k => k.toLowerCase() === group.toLowerCase())
  return k === undefined ? undefined : g.share[k]
}

function where(target: string, profiles: Profile[]) {
  if (target === '*') return 'todas as contas'
  const p = profiles.find(p => p.name === target)
  return p ? `só na conta ${p.num} (${p.name})` : `só no perfil '${target}'`
}

function groupsText(g: Groups, profiles: Profile[]) {
  const rows = Object.keys(g.share).map(k => `  ${k.padEnd(20)} ${where(g.share[k]!, profiles)}`)
  return [
    rows.length ? `Grupos compartilhados:\n${rows.join('\n')}` : 'Nenhum grupo compartilhado. Cada conta mantém a própria barra lateral.',
    '',
    `Grupos nesta conta: ${g.groups.length ? g.groups.join(', ') : '(nenhum)'}`,
    'Mudanças valem na próxima troca de conta (ou /acc aplicar).',
  ].join('\n')
}

// O diálogo de escolha do próprio app. undefined quando fechado sem resposta,
// ou quando não há ninguém para responder (claude -p).
async function ask($: EngineInterface, question: string, options: string[], header: string) {
  try {
    return await $.ui.ask(question, { options, header })
  } catch {
    return undefined
  }
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    await $.command.register({
      name: 'acc',
      description: 'Trocar a conta do app Claude sem fazer logout (abre um menu)',
      argumentHint: '[número | share | grupos | aplicar | ajuda]',
    })
    return next(e)
  })

  on('command.run', { command: 'acc' }, async ($, e) => {
    const answer = (text: string) => ({ text, isTextDisplayOnly: true as const })
    const [verb = '', arg = '', to = ''] = e.args.trim().split(/\s+/)
    const run = async (args: string[], after: string) => {
      const r = await cdswap($, args)
      if (r.exitCode !== 0) return answer(`Falhou: ${clean(r.stdout + r.stderr)}`)
      return answer(after || clean(r.stdout))
    }

    let listed
    try {
      listed = await cdswap($, ['list'])
    } catch {
      return answer('Não consegui rodar o PowerShell para o cdswap.')
    }
    const profiles = parseList(listed.stdout)
    const current = profiles.find(p => p.isActive)
    const others = profiles.filter(p => !p.isActive)
    const findProfile = (s: string) => profiles.find(p => p.num === s) ?? profiles.find(p => p.name === s)

    const switchTo = (target: Profile | undefined, typed: string) => {
      if (!target || !NAME.test(target.name)) {
        return answer(`Não existe a conta '${typed}'.\n\n${profiles.length ? listing(profiles) : HELP}`)
      }
      if (target.isActive) return answer(`O app já está na conta ${target.num} (${target.name}).`)
      return run(['use', target.name, '-Detach'], `Trocando para ${target.num} (${target.name}). ${CLOSES}`)
    }

    // escolhe o grupo (se não veio), depois onde ele fica (se não veio), e oferece trocar já
    const share = async (groupArg: string, toArg: string) => {
      const g = await readGroups($)
      if (!g) return answer('Não consegui ler os grupos da barra lateral.')

      let group = groupArg
      if (!group) {
        const names = g.groups.filter(n => NAME.test(n))
        const skipped = g.groups.length - names.length
        if (!names.length) {
          return answer('Esta conta não tem grupos na barra lateral com nome simples (letras, números, ".", "_" ou "-"). Crie ou renomeie um grupo e tente de novo.')
        }
        const label = (n: string) => {
          const s = shareOf(g, n)
          return s ? `${n} (hoje: ${where(s, profiles)})` : n
        }
        for (let i = 0; !group; i += 3) {
          if (i >= names.length) i = 0
          const page = names.slice(i, i + 3)
          const opts = page.map(label)
          if (names.length > 3) opts.push(MORE)
          if (opts.length === 1) { group = page[0]!; break }
          const pick = await ask($, 'Qual grupo da barra lateral?', opts, 'Grupo')
          if (pick === undefined) return answer('Nada foi mudado.')
          if (pick === MORE) continue
          const at = opts.indexOf(pick)
          group = at >= 0 ? page[at]! : pick.trim()
        }
        if (skipped && !names.includes(group)) {
          return answer(`Não existe o grupo '${group}' com esse nome. Nomes com espaço não funcionam: renomeie o grupo na barra lateral.`)
        }
      }
      if (!NAME.test(group)) return answer('Nome de grupo inválido (use letras, números, ".", "_" ou "-").')
      if (!g.groups.some(n => n.toLowerCase() === group.toLowerCase())) {
        return answer(`Não existe o grupo '${group}' nesta conta. Grupos aqui: ${g.groups.join(', ') || '(nenhum)'}.`)
      }

      const now = shareOf(g, group)
      let target: string | undefined // nome do perfil, '*' ou 'parar'
      if (toArg) {
        if (['todas', 'todos', 'all', '*'].includes(toArg.toLowerCase())) target = '*'
        else {
          const p = findProfile(toArg)
          if (!p) return answer(`Não existe a conta '${toArg}'.`)
          target = p.name
        }
      } else {
        const ALL = 'Em todas as contas'
        const STOP = 'Parar de compartilhar'
        const opts = others.slice(0, now ? 2 : 3).map(p => `Só na conta ${p.num} (${p.name})`)
        opts.push(ALL)
        if (now) opts.push(STOP)
        const pick = await ask(
          $,
          `Onde o grupo '${group}' deve ficar?${now ? ` Hoje: ${where(now, profiles)}.` : ''}`,
          opts,
          'Compartilhar',
        )
        if (pick === undefined) {
          return answer(`Use: /acc share ${group} <conta>  ou  /acc share ${group} todas`)
        }
        if (pick === ALL) target = '*'
        else if (pick === STOP) target = 'parar'
        else {
          const at = opts.indexOf(pick)
          const p = at >= 0 ? others[at] : findProfile(pick.trim())
          if (!p) return answer(`Não existe a conta '${pick}'.`)
          target = p.name
        }
      }

      let said: string
      if (target === 'parar') {
        const r = await cdswap($, ['unshare-group', group])
        if (r.exitCode !== 0) return answer(`Falhou: ${clean(r.stdout + r.stderr)}`)
        return answer(`O grupo '${group}' não é mais compartilhado. Cada conta fica com o que já tem.`)
      }
      const r = await cdswap($, target === '*' ? ['share-group', group] : ['share-group', group, target])
      if (r.exitCode !== 0) return answer(`Falhou: ${clean(r.stdout + r.stderr)}`)
      if (target === '*') {
        said = `O grupo '${group}' agora fica em todas as contas, nos dois sentidos.`
      } else {
        const p = profiles.find(p => p.name === target)!
        said = `O grupo '${group}' agora fica só na conta ${p.num} (${p.name}) e sai das outras. Os arquivos que saem ficam guardados em ~\\.claude-desktop-swap\\moved.`
      }

      // a cópia acontece ao entrar na conta de destino: oferece trocar já
      const dest = target === '*' ? others[0] : profiles.find(p => p.name === target && !p.isActive)
      if (!dest) return answer(`${said}\nVale na próxima troca de conta (ou /acc aplicar).`)
      const NOW = `Trocar para ${dest.num} (${dest.name}) agora`
      const pick = await ask($, `${said} Trocar de conta agora para aplicar?`, [NOW, 'Depois'], 'Aplicar')
      if (pick === NOW) {
        const r2 = await cdswap($, ['use', dest.name, '-Detach'])
        if (r2.exitCode !== 0) return answer(`${said}\nA troca falhou: ${clean(r2.stdout + r2.stderr)}`)
        return answer(`${said}\nTrocando para ${dest.num} (${dest.name}). ${CLOSES}`)
      }
      return answer(`${said}\nVale na próxima troca de conta.`)
    }

    switch (verb) {
      case '': {
        if (!profiles.length) return answer(`Nenhuma conta salva ainda.\n\n${HELP}`)
        const SHARE = 'Compartilhar um grupo'
        const GROUPS = 'Ver grupos'
        const accounts = others.slice(0, 2)
        const opts = [...accounts.map(p => `Trocar para ${p.num} (${p.name})`), SHARE, GROUPS]
        const pick = await ask(
          $,
          current ? `Você está na conta ${current.num} (${current.name}). O que quer fazer?` : 'O que quer fazer?',
          opts,
          'Conta',
        )
        if (pick === undefined) return answer(listing(profiles))
        if (pick === SHARE) return share('', '')
        if (pick === GROUPS) {
          const g = await readGroups($)
          return answer(g ? groupsText(g, profiles) : 'Não consegui ler os grupos.')
        }
        const at = opts.indexOf(pick)
        if (at >= 0 && at < accounts.length) return switchTo(accounts[at], pick)
        // texto livre em "Outro": um número ou nome de conta
        return switchTo(findProfile(pick.trim()), pick.trim())
      }
      case 'ajuda':
      case 'help':
        return answer(HELP)
      case 'lista':
      case 'list':
        return answer(profiles.length ? listing(profiles) : `Nenhuma conta salva ainda.\n\n${HELP}`)
      case 'grupos':
      case 'groups': {
        const g = await readGroups($)
        return answer(g ? groupsText(g, profiles) : 'Não consegui ler os grupos.')
      }
      case 'share':
      case 'compartilhar':
        return share(arg, to)
      case 'parar':
      case 'unshare':
        if (!arg || !NAME.test(arg)) return answer('Use: /acc parar <nome do grupo>')
        return run(['unshare-group', arg], `O grupo '${arg}' não é mais compartilhado. Cada conta fica com o que já tem.`)
      case 'aplicar':
        return run(['apply', '-Detach'], `Aplicando o compartilhamento na conta atual. ${CLOSES}`)
      case 'salvar': {
        if (!NAME.test(arg)) return answer('Use: /acc salvar <perfil>  (letras, números, ".", "_" ou "-")')
        return run(['save', arg, '-Detach'], `Salvando a conta atual como '${arg}'. ${CLOSES}`)
      }
      case 'sair': {
        const st = clean((await cdswap($, ['status'])).stdout)
        if (!/Signed in\s*:\s*profile/.test(st)) {
          return answer('A conta atual ainda não foi salva. Rode /acc salvar <perfil> antes, senão ela se perde.')
        }
        return run(['clear', '-Detach'], `Indo para a tela de login sem fazer logout. ${CLOSES}\nDepois de entrar com a outra conta, rode /acc salvar <perfil>.`)
      }
    }

    return switchTo(findProfile(verb), verb)
  })
}
