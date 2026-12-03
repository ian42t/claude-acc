import type { EngineInterface, Register } from 'claude-code'

// /acc                       lista as contas salvas (com número)
// /acc <número|perfil>       troca o app para essa conta (fecha e reabre o app)
// /acc salvar <perfil>       salva a conta em que o app está agora
// /acc sair                  volta para a tela de login SEM fazer logout
// /acc grupos                mostra o que é compartilhado entre as contas
// /acc compartilhar <grupo>          o grupo da barra lateral vai para todas as contas
// /acc compartilhar <grupo> <conta>  o grupo fica só nessa conta e sai das outras
// /acc parar <grupo>         para de compartilhar esse grupo
// /acc aplicar               aplica o compartilhamento na conta atual (fecha e reabre o app)
//
// Tudo é feito pelo bin/cdswap.ps1 deste plugin. O que fecha o app roda com -Detach,
// num processo que sobrevive ao app fechar.

const NAME = /^[A-Za-z0-9._-]+$/

const HELP = [
  'Comandos do /acc:',
  '  /acc                       lista as contas salvas',
  '  /acc <número|perfil>       troca de conta (o app fecha e reabre)',
  '  /acc salvar <perfil>       salva a conta em que o app está agora',
  '  /acc sair                  vai para a tela de login sem fazer logout',
  '  /acc grupos                mostra o que é compartilhado',
  '  /acc compartilhar <grupo>  o grupo vai para todas as contas, nos dois sentidos',
  '  /acc compartilhar <grupo> <conta>',
  '                             o grupo fica só nessa conta e sai das outras',
  '  /acc parar <grupo>         para de compartilhar esse grupo',
  '  /acc aplicar               aplica o compartilhamento agora, sem trocar de conta',
  '',
  'Primeira vez:',
  '  1. /acc salvar pessoal      (com a primeira conta logada)',
  '  2. /acc sair                (NUNCA use o "Log out" do app numa conta salva)',
  '  3. entre com a outra conta no app (no navegador, escolha "Usar outra conta")',
  '  4. /acc salvar trabalho',
  'Depois: /acc 1, /acc 2',
].join('\n')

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
  return `${rows.join('\n')}\n\nUse /acc <número> para trocar. /acc ajuda mostra todos os comandos.`
}

const CLOSES = 'O app vai fechar em instantes e reabrir. Se algo der errado, veja ~\\.claude-desktop-swap\\last-run.log.'

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    await $.command.register({
      name: 'acc',
      description: 'Trocar a conta do app Claude sem fazer logout (/acc ajuda)',
      argumentHint: '[número | salvar <perfil> | sair | grupos | ajuda]',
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

    switch (verb) {
      case '':
        return answer(profiles.length ? listing(profiles) : `Nenhuma conta salva ainda.\n\n${HELP}`)
      case 'ajuda':
      case 'help':
        return answer(HELP)
      case 'grupos':
        return run(['groups'], '')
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
      case 'compartilhar': {
        if (!arg) return answer('Use: /acc compartilhar <grupo> [conta]')
        if (!NAME.test(arg)) return answer('Nome de grupo inválido (use letras, números, ".", "_" ou "-").')
        if (!to) return run(['share-group', arg], `O grupo '${arg}' agora vai para todas as contas, nos dois sentidos. Vale na próxima troca (ou /acc aplicar).`)
        const dest = profiles.find(p => p.num === to) ?? profiles.find(p => p.name === to)
        if (!dest) return answer(`Não existe a conta '${to}'.`)
        return run(['share-group', arg, dest.name], `O grupo '${arg}' agora fica só na conta ${dest.num} (${dest.name}) e sai das outras (os arquivos ficam guardados em ~\\.claude-desktop-swap\\moved). Vale na próxima troca (ou /acc aplicar).`)
      }
      case 'parar':
        if (!arg || !NAME.test(arg)) return answer('Use: /acc parar <nome do grupo>')
        return run(['unshare-group', arg], '')
      case 'aplicar':
        return run(['apply', '-Detach'], `Aplicando o compartilhamento na conta atual. ${CLOSES}`)
    }

    const target = profiles.find(p => p.num === verb) ?? profiles.find(p => p.name === verb)
    if (!target || !NAME.test(target.name)) {
      return answer(`Não existe a conta '${verb}'.\n\n${profiles.length ? listing(profiles) : HELP}`)
    }
    if (target.isActive) return answer(`O app já está na conta ${target.num} (${target.name}).`)
    return run(['use', target.name, '-Detach'], `Trocando para ${target.num} (${target.name}). ${CLOSES}`)
  })
}
