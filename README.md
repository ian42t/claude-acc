# /acc — trocar de conta no app Claude (Windows)

O comando `/acc` troca o app Claude desktop entre contas salvas **sem fazer logout**. Ele serve, por exemplo, para usar uma conta pessoal e uma conta do trabalho no mesmo PC, digitando só `/acc 1` ou `/acc 2` dentro do app. Também dá para escolher quais grupos da barra lateral (e as sessões deles) aparecem nas duas contas.

> Projeto não oficial, sem vínculo com a Anthropic. Funciona só no **Windows**, com o app Claude desktop. Foi testado com a versão da Microsoft Store.

## Instalação

Num terminal com o Claude Code:

```
/plugin install acc --marketplace ian42t/claude-acc
```

Responda `y` para adicionar o marketplace e escolha o escopo (usuário). Ou, num terminal comum:

```
claude plugin install acc --marketplace ian42t/claude-acc
```

Depois, abra uma sessão nova no app e digite `/acc ajuda`.

## Primeira vez

1. Com a primeira conta logada no app, digite `/acc`. Ele pergunta se você quer salvar a conta, com que nome e com qual atalho (por exemplo `1`).
2. `/acc sair`: vai para a tela de login **sem** fazer logout.
3. Entre com a outra conta. Quando o navegador abrir, escolha **"Usar outra conta"**, senão o Google reaproveita a conta que já está logada.
4. Digite `/acc` de novo e salve essa conta também (por exemplo com o atalho `2`).

A partir daí, digite só `/acc` para abrir um menu: trocar de conta, compartilhar um grupo, mudar os atalhos ou ver os grupos, tudo com um clique. Também dá para digitar o atalho direto: `/acc 1`, `/acc 2`. A dica ao lado do `/acc` mostra o atalho de cada conta.

## Compartilhar grupos entre as contas (opcional)

Cada conta tem a própria barra lateral e as próprias sessões. Um grupo que não está na lista fica só na conta em que está. Para levar um grupo de uma conta para a outra, use `/acc share` (ou o menu do `/acc`): ele pergunta qual grupo e onde ele deve ficar. Ou digite direto:

```
/acc share app-interno todas           # o grupo fica em todas as contas, nos dois sentidos
/acc share projeto-cliente 2           # o grupo fica só na conta 2 e sai das outras
/acc grupos                            # mostra o que está configurado
/acc parar app-interno                 # para de compartilhar
/acc aplicar                           # aplica agora na conta atual, sem trocar de conta
```

A cópia acontece a cada troca de conta (ou com `/acc aplicar`). Se a mesma sessão existe nas duas, vale a versão mais recente. Uma sessão apagada numa conta não volta pela cópia. Quando um grupo sai de uma conta, os arquivos das sessões dele são movidos para `%USERPROFILE%\.claude-desktop-swap\moved`, nunca apagados.

### Dados de clientes

Uma sessão aberta numa conta é processada nessa conta: o conteúdo vai para a Anthropic sob os termos dela. Numa conta pessoal valem os termos de consumidor e as configurações de privacidade dela, e não os da conta da empresa. Por isso:

- Grupos com dados de clientes: compartilhe **só com a conta da empresa** (`/acc share <grupo> <conta da empresa>`), ou não compartilhe.
- Compartilhe nos dois sentidos só projetos sem dados reais de clientes.
- Antes de usar, confira com a TI da sua empresa se misturar contas no mesmo PC é permitido.

## Regras importantes

- **Nunca use "Log out" no app numa conta salva.** O logout cancela a sessão no servidor, e o perfil salvo para de funcionar. Para entrar com outra conta, use `/acc sair`.
- Trocar de conta **fecha e reabre o app**, e isso encerra as sessões do Code que estiverem rodando.
- Os chats da aba Chat (claude.ai) ficam nos servidores, separados por conta. Esses não dá para compartilhar.
- Antes de cada troca é feito um backup em `%USERPROFILE%\.claude-desktop-swap\backups`. O log da última troca fica em `%USERPROFILE%\.claude-desktop-swap\last-run.log`.

## Como funciona

`bin/cdswap.ps1` guarda, por perfil, só o cookie de sessão do app (`Network\Cookies`) e três entradas de login do `config.json`, na pasta de dados do app. Esses dados ficam em `%USERPROFILE%\.claude-desktop-swap\profiles` e continuam criptografados pelo Windows para o seu usuário (DPAPI): só funcionam na sua conta do Windows, neste PC. Nada é enviado para lugar nenhum.

Na troca, o script fecha o app, salva o perfil atual, coloca o login do outro perfil e reabre o app. Ele roda num processo separado, criado pelo WMI, porque um processo filho do app morreria junto com ele.

O script também funciona sozinho no PowerShell (`powershell -ExecutionPolicy Bypass -File bin\cdswap.ps1 help`). Ele pode trocar junto a conta do Claude Code no terminal, se você usa o `cswap` (`cdswap link <perfil> <conta do cswap>`).
