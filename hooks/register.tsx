import type { EngineInterface, Register } from 'claude-code'

// /acc                         menu: trocar de conta, compartilhar um grupo, atalhos, grupos.
//                              Se a conta atual não está salva, oferece salvar (nome + atalho).
// /acc <atalho|perfil>         troca o app para essa conta (fecha e reabre o app)
// /acc salvar <perfil> [atalho] salva a conta em que o app está agora
// /acc atalho [conta] [atalho] escolhe o atalho de uma conta (menu no que faltar)
// /acc share [grupo] [conta]   escolhe onde um grupo da barra lateral fica (menu no que faltar)
// /acc parar <grupo>           para de compartilhar esse grupo
// /acc grupos                  mostra o que é compartilhado
// /acc aplicar                 aplica o compartilhamento na conta atual (fecha e reabre o app)
// /acc sair                    volta para a tela de login SEM fazer logout
//
// Tudo é feito pelo bin/cdswap.ps1 deste plugin. O que fecha o app roda com -Detach,
// num processo que sobrevive ao app fechar.

const NAME = /^[A-Za-z0-9._-]+$/
const KEY = /^[A-Za-z0-9._-]{1,20}$/
// palavras do próprio /acc, que não podem ser atalho de conta
const RESERVED = new Set([
  'ajuda', 'help', 'lista', 'list', 'grupos', 'groups', 'share', 'compartilhar', 'parar', 'unshare',
  'aplicar', 'salvar', 'sair', 'atalho', 'atalhos', 'menu', 'mais',
])

const HELP = [
  'Comandos do /acc:',
  '  /acc                          menu (trocar de conta, compartilhar, atalhos, grupos)',
  '  /acc <atalho>                 troca de conta, ex.: /acc 1 (o app fecha e reabre)',
  '  /acc atalho                   escolhe o atalho de cada conta',
  '  /acc share                    escolhe um grupo e onde ele fica',
  '  /acc share <grupo> <atalho>   o grupo fica só nessa conta e sai das outras',
  '  /acc share <grupo> todas      o grupo fica em todas as contas, nos dois sentidos',
  '  /acc parar <grupo>            para de compartilhar esse grupo',
  '  /acc grupos                   mostra o que é compartilhado',
  '  /acc aplicar                  aplica o compartilhamento agora, sem trocar de conta',
  '  /acc salvar <nome> [atalho]   salva a conta em que o app está agora',
  '  /acc sair                     vai para a tela de login sem fazer logout',
  '',
  'Primeira vez: com uma conta logada no app, digite /acc e salve. Depois /acc sair,',
  'entre com a outra conta (no navegador, escolha "Usar outra conta") e digite /acc de novo.',
  'NUNCA use o "Log out" do app numa conta salva.',
].join('\n')

const CLOSES = 'O app vai fechar em instantes e reabrir. Se algo der errado, veja ~\\.claude-desktop-swap\\last-run.log.'
const MORE_GROUPS = 'Mais grupos…'
const DEFAULT_HINT = '[atalho da conta | share | atalho | grupos | ajuda]'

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

function lastJson<T>(stdout: string): T | null {
  const line = stdout.trim().split(/\r?\n/).pop() ?? ''
  try {
    return JSON.parse(line) as T
  } catch {
    return null
  }
}

type Profile = { name: string; key: string; active: boolean }
type Accounts = { signedIn: boolean; current: string | null; profiles: Profile[] }

async function loadAccounts($: EngineInterface): Promise<Accounts | null> {
  const r = await cdswap($, ['list', '-Json'])
  if (r.exitCode !== 0) return null
  const a = lastJson<Accounts>(r.stdout)
  if (!a) return null
  return { signedIn: !!a.signedIn, current: a.current ?? null, profiles: a.profiles ?? [] }
}

function hintFor(profiles: { name: string; key: string }[]) {
  if (!profiles.length) return DEFAULT_HINT
  return `[${profiles.map(p => `${p.key} = ${p.name}`).join(', ')} · share · atalho · grupos · ajuda]`
}

// A dica ao lado de /acc mostra as contas de verdade ("1 = pessoal, 2 = trabalho").
// Lida direto dos arquivos, sem PowerShell, para não atrasar o início da sessão.
async function quickHint($: EngineInterface) {
  try {
    const custom = await $.env.get('CDSWAP_HOME')
    const home = custom ?? `${await $.env.get('USERPROFILE')}\\.claude-desktop-swap`
    const names = (await $.fs.list(`${home}\\profiles`))
      .filter(e => e.kind === 'dir' && NAME.test(e.name))
      .map(e => e.name)
      .sort((a, b) => (a.toLowerCase() < b.toLowerCase() ? -1 : a.toLowerCase() > b.toLowerCase() ? 1 : 0))
    let state: { shortcuts?: Record<string, string>; links?: Record<string, string> } = {}
    try {
      state = JSON.parse((await $.fs.read(`${home}\\state.json`)).replace(/^﻿/, ''))
    } catch {}
    return hintFor(names.map((name, i) => ({ name, key: state.shortcuts?.[name] ?? state.links?.[name] ?? String(i + 1) })))
  } catch {
    return DEFAULT_HINT
  }
}

function listing(profiles: Profile[]) {
  const rows = profiles.map(p => `${p.active ? '→' : '  '} ${p.key.padEnd(4)} ${p.name}${p.active ? '  (atual)' : ''}`)
  return `${rows.join('\n')}\n\nDigite /acc para abrir o menu, ou /acc <atalho> para trocar direto.`
}

type Groups = { profile: string | null; groups: string[]; share: Record<string, string> }

async function readGroups($: EngineInterface): Promise<Groups | null> {
  const r = await cdswap($, ['groups', '-Json'])
  if (r.exitCode !== 0) return null
  const g = lastJson<Groups>(r.stdout)
  return g ? { profile: g.profile ?? null, groups: g.groups ?? [], share: g.share ?? {} } : null
}

function shareOf(g: Groups, group: string): string | undefined {
  const k = Object.keys(g.share).find(k => k.toLowerCase() === group.toLowerCase())
  return k === undefined ? undefined : g.share[k]
}

function where(target: string, profiles: Profile[]) {
  if (target === '*') return 'todas as contas'
  const p = profiles.find(p => p.name === target)
  return p ? `só na conta ${p.key} (${p.name})` : `só no perfil '${target}'`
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

// Atalhos sugeridos: os primeiros números livres.
function freeNumbers(used: string[], n: number) {
  const out: string[] = []
  for (let i = 1; out.length < n && i < 100; i++) if (!used.includes(String(i))) out.push(String(i))
  return out
}

// O que há de errado com um atalho, ou undefined se ele serve.
function badKey(key: string, profiles: Profile[], forName: string) {
  if (!KEY.test(key)) return 'Use só letras, números, ".", "_" ou "-" (até 20).'
  if (RESERVED.has(key.toLowerCase())) return `'${key}' é um comando do /acc. Escolha outro.`
  const other = profiles.find(p => p.name !== forName && (p.key.toLowerCase() === key.toLowerCase() || p.name.toLowerCase() === key.toLowerCase()))
  if (other) return `'${key}' já leva para a conta '${other.name}'.`
  return undefined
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

let hint = DEFAULT_HINT

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    hint = await quickHint($)
    await $.command.register({
      name: 'acc',
      description: 'Trocar a conta do app Claude sem fazer logout (abre um menu)',
      argumentHint: hint,
    })
    return next(e)
  })

  on('command.describe', { command: 'acc' }, async ($, e, next) => {
    return next({ ...e, argumentHint: hint })
  })

  on('command.run', { command: 'acc' }, async ($, e) => {
    const answer = (text: string) => ({ text, isTextDisplayOnly: true as const })
    const [verb = '', arg = '', to = ''] = e.args.trim().split(/\s+/)

    const accounts = await loadAccounts($).catch(() => null)
    if (!accounts) return answer('Não consegui rodar o cdswap (PowerShell). Veja se o plugin está instalado direito.')
    const profiles = accounts.profiles
    const current = profiles.find(p => p.active)
    const others = profiles.filter(p => !p.active)
    const findProfile = (s: string) =>
      profiles.find(p => p.key.toLowerCase() === s.toLowerCase()) ?? profiles.find(p => p.name.toLowerCase() === s.toLowerCase())

    // depois de mudar contas ou atalhos, a dica do comando acompanha
    const refreshHint = async () => {
      hint = await quickHint($)
      $.ui.invalidate('command.describe')
    }
    const run = async (args: string[], after: string) => {
      const r = await cdswap($, args)
      if (r.exitCode !== 0) return answer(`Falhou: ${clean(r.stdout + r.stderr)}`)
      return answer(after || clean(r.stdout))
    }

    const switchTo = (target: Profile | undefined, typed: string) => {
      if (!target || !NAME.test(target.name)) {
        return answer(`Não existe a conta '${typed}'.\n\n${profiles.length ? listing(profiles) : HELP}`)
      }
      if (target.active) return answer(`O app já está na conta ${target.key} (${target.name}).`)
      return run(['use', target.name, '-Detach'], `Trocando para ${target.key} (${target.name}). ${CLOSES}`)
    }

    // ----- salvar a conta atual: nome e atalho
    const save = async (nameArg: string, keyArg: string) => {
      if (!accounts.signedIn) {
        return answer('O app não está logado em nenhuma conta. Entre com uma conta no app e digite /acc de novo.')
      }
      let name = nameArg
      if (!name) {
        const SKIP = 'Agora não'
        const ideas = ['pessoal', 'trabalho', 'cliente', 'outra'].filter(n => !profiles.some(p => p.name === n)).slice(0, 2)
        const pick = await ask(
          $,
          'Esta conta ainda não está salva no /acc. Quer salvar agora? Escolha um nome (ou digite outro em "Other"). O app fecha e reabre.',
          [...ideas, SKIP],
          'Salvar conta',
        )
        if (pick === undefined || pick === SKIP) {
          return answer(`Nada foi salvo. Para salvar depois: /acc salvar <nome>${profiles.length ? `\n\n${listing(profiles)}` : ''}`)
        }
        name = pick.trim()
      }
      if (!NAME.test(name)) return answer(`Nome inválido: '${name}'. Use letras, números, ".", "_" ou "-".`)
      if (profiles.some(p => p.name.toLowerCase() === name.toLowerCase() && !p.active)) {
        return answer(`Já existe uma conta salva com o nome '${name}'. Escolha outro nome.`)
      }

      let key = keyArg
      if (!key) {
        const nums = freeNumbers(profiles.filter(p => p.name !== name).map(p => p.key), 3)
        const pick = await ask(
          $,
          `Qual atalho para '${name}'? Depois é só digitar /acc <atalho> para entrar nela. Pode digitar uma letra ou palavra em "Other".`,
          nums,
          'Atalho',
        )
        if (pick === undefined) return answer(`Nada foi salvo. Para salvar: /acc salvar ${name} <atalho>`)
        key = pick.trim()
      }
      const bad = badKey(key, profiles, name)
      if (bad) return answer(`${bad} Nada foi salvo.`)

      const r = await cdswap($, ['save', name, key, '-Detach'])
      if (r.exitCode !== 0) return answer(`Falhou: ${clean(r.stdout + r.stderr)}`)
      return answer(`Salvando esta conta como '${name}', com o atalho ${key} (/acc ${key}). ${CLOSES}`)
    }

    // ----- atalho de uma conta
    const shortcut = async (accountArg: string, keyArg: string) => {
      if (!profiles.length) return save('', '')
      let p = accountArg ? findProfile(accountArg) : undefined
      if (accountArg && !p) return answer(`Não existe a conta '${accountArg}'.`)
      if (!p) {
        if (profiles.length === 1) p = profiles[0]
        else {
          const opts = profiles.slice(0, 4).map(x => `${x.name} (hoje: /acc ${x.key})`)
          const pick = await ask($, 'De qual conta você quer mudar o atalho?', opts, 'Atalho')
          if (pick === undefined) return answer(listing(profiles))
          const at = opts.indexOf(pick)
          p = at >= 0 ? profiles[at] : findProfile(pick.trim())
          if (!p) return answer(`Não existe a conta '${pick}'.`)
        }
      }
      if (!p) return answer('Nenhuma conta salva ainda.')
      const acct: Profile = p
      let key = keyArg
      if (!key) {
        const nums = freeNumbers(profiles.filter(x => x.name !== acct.name).map(x => x.key), 3).filter(n => n !== acct.key)
        const pick = await ask(
          $,
          `Hoje a conta '${acct.name}' abre com /acc ${acct.key}. Qual atalho você quer? Pode digitar uma letra ou palavra em "Other".`,
          nums.length >= 2 ? nums : [...nums, 'Manter'],
          'Atalho',
        )
        if (pick === undefined || pick === 'Manter') return answer('Nada foi mudado.')
        key = pick.trim()
      }
      const bad = badKey(key, profiles, acct.name)
      if (bad) return answer(`${bad} Nada foi mudado.`)
      const r = await cdswap($, ['shortcut', acct.name, key])
      if (r.exitCode !== 0) return answer(`Falhou: ${clean(r.stdout + r.stderr)}`)
      await refreshHint()
      return answer(`Pronto: /acc ${key} agora leva para a conta '${acct.name}'.`)
    }

    // ----- compartilhar um grupo: qual grupo, onde fica, e oferece trocar já
    const share = async (groupArg: string, toArg: string) => {
      const g = await readGroups($)
      if (!g) return answer('Não consegui ler os grupos da barra lateral.')

      let group = groupArg
      if (!group) {
        const names = g.groups.filter(n => NAME.test(n))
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
          if (names.length > 3) opts.push(MORE_GROUPS)
          if (opts.length === 1) { group = page[0]!; break }
          const pick = await ask($, 'Qual grupo da barra lateral?', opts, 'Grupo')
          if (pick === undefined) return answer('Nada foi mudado.')
          if (pick === MORE_GROUPS) continue
          const at = opts.indexOf(pick)
          group = at >= 0 ? page[at]! : pick.trim()
        }
      }
      if (!NAME.test(group)) return answer('Nome de grupo inválido. Nomes com espaço não funcionam: renomeie o grupo na barra lateral.')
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
        const dests = others.slice(0, now ? 2 : 3)
        const opts = dests.map(p => `Só na conta ${p.key} (${p.name})`)
        opts.push(ALL)
        if (now) opts.push(STOP)
        const pick = await ask(
          $,
          `Onde o grupo '${group}' deve ficar?${now ? ` Hoje: ${where(now, profiles)}.` : ''}`,
          opts,
          'Compartilhar',
        )
        if (pick === undefined) return answer(`Use: /acc share ${group} <atalho da conta>  ou  /acc share ${group} todas`)
        if (pick === ALL) target = '*'
        else if (pick === STOP) target = 'parar'
        else {
          const at = opts.indexOf(pick)
          const p = at >= 0 ? dests[at] : findProfile(pick.trim())
          if (!p) return answer(`Não existe a conta '${pick}'.`)
          target = p.name
        }
      }

      if (target === 'parar') {
        return run(['unshare-group', group], `O grupo '${group}' não é mais compartilhado. Cada conta fica com o que já tem.`)
      }
      const r = await cdswap($, target === '*' ? ['share-group', group] : ['share-group', group, target])
      if (r.exitCode !== 0) return answer(`Falhou: ${clean(r.stdout + r.stderr)}`)
      let said: string
      if (target === '*') {
        said = `O grupo '${group}' agora fica em todas as contas, nos dois sentidos.`
      } else {
        const p = profiles.find(p => p.name === target)!
        said = `O grupo '${group}' agora fica só na conta ${p.key} (${p.name}) e sai das outras. Os arquivos que saem ficam guardados em ~\\.claude-desktop-swap\\moved.`
      }

      // a cópia acontece ao entrar na conta de destino: oferece trocar já
      const dest = target === '*' ? others[0] : profiles.find(p => p.name === target && !p.active)
      if (!dest) return answer(`${said}\nVale na próxima troca de conta (ou /acc aplicar).`)
      const NOW = `Trocar para ${dest.key} (${dest.name}) agora`
      const pick = await ask($, `${said} Trocar de conta agora para aplicar?`, [NOW, 'Depois'], 'Aplicar')
      if (pick === NOW) {
        const r2 = await cdswap($, ['use', dest.name, '-Detach'])
        if (r2.exitCode !== 0) return answer(`${said}\nA troca falhou: ${clean(r2.stdout + r2.stderr)}`)
        return answer(`${said}\nTrocando para ${dest.key} (${dest.name}). ${CLOSES}`)
      }
      return answer(`${said}\nVale na próxima troca de conta.`)
    }

    // ----- o menu
    const menu = async (intro: string) => {
      if (!accounts.signedIn) {
        return answer(`${intro}O app não está logado em nenhuma conta. Entre com uma conta no app e digite /acc de novo.`)
      }
      if (!accounts.current) return save('', '')
      const SHARE = 'Compartilhar um grupo'
      const MORE = 'Mais opções…'
      const targets = others.slice(0, 2)
      const opts = [...targets.map(p => `Trocar para ${p.key} (${p.name})`), SHARE, MORE]
      const pick = await ask(
        $,
        `${intro}Você está na conta ${current ? `${current.key} (${current.name})` : accounts.current}. O que quer fazer?`,
        opts,
        'Conta',
      )
      if (pick === undefined) return answer(listing(profiles))
      if (pick === SHARE) return share('', '')
      if (pick === MORE) {
        const GROUPS = 'Ver grupos'
        const KEYS = 'Atalhos das contas'
        const HELPOPT = 'Ajuda'
        const p2 = await ask($, 'Mais opções:', [GROUPS, KEYS, HELPOPT], 'Conta')
        if (p2 === GROUPS) {
          const g = await readGroups($)
          return answer(g ? groupsText(g, profiles) : 'Não consegui ler os grupos.')
        }
        if (p2 === KEYS) return shortcut('', '')
        if (p2 === HELPOPT) return answer(HELP)
        if (p2 === undefined) return answer(listing(profiles))
        return switchTo(findProfile(p2.trim()), p2.trim())
      }
      const at = opts.indexOf(pick)
      if (at >= 0 && at < targets.length) return switchTo(targets[at], pick)
      // texto livre em "Other": um atalho ou nome de conta
      return switchTo(findProfile(pick.trim()), pick.trim())
    }

    switch (verb) {
      case '':
        return menu('')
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
      case 'atalho':
      case 'atalhos':
        return shortcut(arg, to)
      case 'parar':
      case 'unshare':
        if (!arg || !NAME.test(arg)) return answer('Use: /acc parar <nome do grupo>')
        return run(['unshare-group', arg], `O grupo '${arg}' não é mais compartilhado. Cada conta fica com o que já tem.`)
      case 'aplicar':
        return run(['apply', '-Detach'], `Aplicando o compartilhamento na conta atual. ${CLOSES}`)
      case 'salvar':
        return save(arg, to)
      case 'sair': {
        if (!accounts.current) {
          return answer('A conta atual ainda não foi salva. Digite /acc para salvar antes, senão ela se perde.')
        }
        return run(['clear', '-Detach'], `Indo para a tela de login sem fazer logout. ${CLOSES}\nDepois de entrar com a outra conta, digite /acc para salvá-la.`)
      }
    }

    const target = findProfile(verb)
    if (target) return switchTo(target, verb)
    // palavra desconhecida: abre o menu em vez de só dar erro
    return menu(`'${verb}' não é uma conta nem um comando do /acc. `)
  })
}
