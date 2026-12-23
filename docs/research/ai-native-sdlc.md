# AI-native SDLC — ce que disent les sources

Recherche du 2026-12-23. Chaque principe porte sa source. Rien n'est déduit d'une page qui n'a pas chargé.

## Sources lues

| # | Source | État |
|---|---|---|
| C | Cours « The AI-native SDLC playbook », 14 leçons — https://academy.claude.com/courses/ai-native-sdlc-playbook (FR : https://academy.claude.com/fr/courses/ai-native-sdlc-playbook, même contenu traduit) | chargé, les 14 leçons lues (`/introduction`, `/capture-intent`, `/requirements-and-design`, `/plan-mode`, `/claude-md`, `/skills-as-institutional-knowledge`, `/parallel-sessions-and-subagents`, `/give-claude-a-feedback-loop`, `/continuous-evals-in-ci`, `/ai-in-the-pr-review-loop`, `/hooks-as-approval-gates`, `/ci-cd-integration-and-deployment`, `/closing-the-loop-on-metrics`, `/closing-thoughts-and-resources`) |
| B | Version une page — https://claude.com/blog/the-ai-native-sdlc-playbook | chargé, tronqué à ~40 % ; complété par les leçons |
| P | « The path to an AI-native SDLC: where and how to start » — https://claude.com/resources/articles/the-path-to-an-ai-native-sdlc-where-and-how-to-start | chargé en entier |
| BP | Claude Code best practices — https://code.claude.com/docs/en/best-practices | chargé (fin de page résumée) |
| CW | Common workflows — https://code.claude.com/docs/en/common-workflows | chargé |
| CR | Code Review — https://code.claude.com/docs/en/code-review | chargé |
| T | How Anthropic teams use Claude Code — https://claude.com/blog/how-anthropic-teams-use-claude-code | chargé |
| A | Building effective agents — https://www.anthropic.com/engineering/building-effective-agents | chargé |
| X | Effective context engineering — https://www.anthropic.com/engineering/effective-context-engineering-for-ai-agents | chargé |
| E | Demystifying evals for AI agents — https://www.anthropic.com/engineering/demystifying-evals-for-ai-agents | chargé |

Non chargé ou redirigé : `academy.claude.com/en/courses/…` (coquille JS vide — l'URL anglaise est celle sans `/en`) ;
`anthropic.com/engineering/claude-code-best-practices` → 308 vers BP ; `anthropic.com/news/how-anthropic-teams-use-claude-code` → 308 vers T.

## Le cadre du cours

Six étapes non linéaires — Plan, Design, Build, Test, Deploy, Maintain — et treize « plays ». Chaque play dit ce
qui change, les étapes, la gouvernance, et **comment le mesurer** (un indicateur avancé, un retardé). Le public
visé est l'entreprise régulée : beaucoup de plays portent sur l'organisation (comités, séparation des rôles,
managed settings), pas sur l'outil. Principe transversal : « Humans remain accountable for every decision that
requires judgment. » (C, `/introduction`)

## Principes

### Plan / Design — dire ce qu'on veut avant de coder

1. **L'intention est un artefact écrit, versionné** (`intent.md`) : problème, résultat attendu, rédigé avec
   l'agent puis corrigé par un humain ; même forme qu'il vienne d'une personne, d'un ticket ou d'une alerte.
   Mesure : temps conversation → intent commité. (C `/capture-intent`)
2. **Spec avant build, dans une session distincte** : l'agent transforme l'intention en `spec.md`
   (exigences + design), un humain tranche le go/no-go. BP recommande : interview → `SPEC.md` → *nouvelle*
   session qui construit. Mesure : commits de spec postérieurs au premier plan = retouches. (C `/requirements-and-design`, BP)
3. **Le plan d'abord** : partir en plan mode (lecture seule), demander fichiers touchés, ordre, tests, risques ;
   itérer jusqu'à ce qu'un autre puisse implémenter depuis le plan seul ; commiter `plan.md` et le tenir à jour si
   l'implémentation diverge. Mesure : part des changements mergés dès la première passe, cycles de retouche.
   (C `/plan-mode`, CW)

### Build — le savoir de l'équipe dans le dépôt

4. **`CLAUDE.md` court, relu comme du code** : commandes build/test/lint, conventions, erreurs récurrentes.
   « Quand Claude fait deux fois la même erreur, ajouter la correction. » N'y mettre que ce que la lecture du
   dépôt ne donne pas. (C `/claude-md`, BP, X)
5. **Skills = savoir institutionnel versionné** ; une règle qui doit *toujours* tenir a besoin d'un garde-fou
   déterministe (hook, check de PR), pas d'une consigne. (C `/skills-as-institutional-knowledge`, BP)
6. **Sessions parallèles, un worktree chacune** ; découper en tâches qui touchent des fichiers différents ;
   commencer par deux ou trois, en ajouter tant que la *review suit*. L'ingénieur orchestre et relit.
   (C `/parallel-sessions-and-subagents`, BP, CW)
7. **Sous-agents spécialisés** au contexte propre : chercheur, simplificateur, **vérificateur** (« lance l'app,
   exerce le comportement modifié et deux parcours voisins, rapporte sans corriger »). (C idem, BP, X)
8. **Le contexte est une ressource finie** : plus petit ensemble de tokens à fort signal, notes persistantes,
   récupération à la demande, sous-agents pour l'exploration bruyante. (X, BP)

### Test — la boucle de feedback dans la session

9. **Donner à l'agent un moyen de vérifier son travail** : une commande qui sort en échec (`make test`), des
   cibles chiffrables, un test rouge d'abord pour un bug, comparaison de captures pour l'UI. « Give Claude
   something it can run that comes back pass or fail. » (C `/give-claude-a-feedback-loop`, BP, A)
10. **Exiger la preuve, pas l'affirmation** : « run build, test, and lint before reporting done, and paste the
    output ». La preuve est la sortie littérale de la commande. (C idem, BP)
11. **Avant un run autonome, cinq questions** : sait-il à quoi ressemble « fini » ? peut-il vérifier ? que peut-il
    toucher ? qu'est-ce qui l'arrête ? qui valide ? (BP ; CW : une tâche planifiée « be explicit about what
    success looks like »)
12. **Evals continues** : 20–50 tâches réelles avec résultat accepté, rejouées quand la configuration de l'agent
    change (`CLAUDE.md`, skills, hooks, modèle) ; chaque incident devient une eval de régression ; noter le
    résultat, pas le chemin. (C `/continuous-evals-in-ci`, E)

### Deploy — la review suit le rythme

13. **L'agent donne et reçoit des reviews** : review agentique en couches, relecture humaine réservée à
    l'intention et au risque ; les erreurs répétées remontent dans `CLAUDE.md`. Mesure : temps jusqu'à la
    première review, part des commentaires résolus sans qu'un humain touche la branche. (C `/ai-in-the-pr-review-loop`, CR)
14. **Un relecteur indépendant de l'auteur** : sous-agent ou seconde session, lecture seule, qui confronte le
    diff à la spec (« skip style », seuls les écarts de correction). Schéma évaluateur–optimiseur. Une review
    sans finding ne prouve rien. (BP, A, CR)
15. **Séparation des rôles** : les findings n'approuvent ni ne bloquent ; l'approbation reste humaine (branch
    protection). (C `/ai-in-the-pr-review-loop`)
16. **Les approbations sont des hooks** qui autorisent, demandent ou bloquent — et un blocage explique la voie
    vers l'approbation. (C `/hooks-as-approval-gates`)
17. **L'agent agit jusqu'à la porte de la production et ne la franchit pas** : lecture seule d'abord, puis des
    étapes qui n'ouvrent que des PR, autonomie par palier (dev libre, prod autorisée par un humain), rollback
    répété. (C `/ci-cd-integration-and-deployment`)

### Maintain — fermer la boucle

18. **Détection déterministe, réponse graduée** : bande de contrôle (moyenne ± σ), 1σ on journalise, 2σ
    diagnostic en lecture seule, 3σ proposition en PR ; une rupture devient une nouvelle intention.
    (C `/closing-the-loop-on-metrics`)
19. **Une porte de confiance indépendante entre étapes** : check déterministe ou agent relecteur adverse. (C idem)

### Mesurer

20. **Un chiffre de vitesse, un chiffre de qualité, contre une base** : p. ex. délai médian ticket → déploiement,
    et taux de régression (reverts ÷ PR mergées). Le nombre de PR est un mauvais indicateur seul. (P)
21. **Trouver le goulot avant d'outiller** : mesurer où le travail *attend* le plus longtemps, corriger avec une
    équipe, recommencer. (P)
22. **Les indicateurs qui reviennent** : succès CI à la première passe des changements écrits par l'agent,
    cycles de retouche par changement, temps plan → PR mergée, temps de review par PR. (C `/plan-mode`,
    `/give-claude-a-feedback-loop`)

### Garde-fous d'agent

23. **Simplicité d'abord ; vérité terrain à chaque pas ; conditions d'arrêt** (itérations max, points de
    contrôle humains). (A)
24. **Corriger tôt** : interrompre, rembobiner un checkpoint, repartir d'un contexte propre après deux échecs.
    (BP)

## Les principes face à Scope

État au 2026-12-23. « Livré » renvoie à la section *Le cycle d'une task* de `SPEC.md` §4.3.

| # | Principe | Scope | Ce qui le porte, ou ce qui manque |
|---|---|---|---|
| 1 | Intention écrite | partiel | Le brief (`TaskRecord.prompt`), gardé et relisible ; l'issue GitHub en tête quand il y en a une. Pas de gabarit d'intention. |
| 2 | Spec avant build, session distincte | absent | Un thread peut écrire une spec, rien ne l'organise. Proposé : une task « spec » dont le livrable devient le brief de la suivante. |
| 3 | Le plan d'abord | partiel → livré | Le plan de l'agent est lu des hooks et montré (carte Plan) ; l'étape `Design` le rend visible, le fichier de contexte le demande. Arrêt pour relecture sur demande : `scope task new --plan` (mode plan du driver). |
| 4 | `CLAUDE.md` court et relu | couvert | Scope n'écrit jamais dans le fichier du dépôt ; le contexte de task va dans un compagnon. Le contexte rappelle « deux fois la même erreur → une règle ». |
| 5 | Skills versionnés, garde-fou déterministe | couvert | Skills du dépôt copiés dans les sandboxes ; hooks git des sandboxes (`pre-commit`, `pre-push`). |
| 6 | Sessions parallèles, un worktree chacune | couvert | C'est le modèle de Scope : task = worktrees, budget d'agents. |
| 7 | Sous-agents spécialisés, vérificateur | partiel → livré | Sous-agents montrés ; le vérificateur est le relecteur de `scope task review` (14). |
| 8 | Le contexte est fini | couvert | Fichier de contexte court, `@task:` à la demande, jauge de contexte, compactions lues. |
| 9 | Un moyen de vérifier | absent → livré | Checks d'une task, `scope task verify`. Avant : seulement les jalons d'une mission. |
| 10 | La preuve, pas l'affirmation | absent → livré | Verdict et fin du log gardés sur le record, montrés dans l'inspecteur et `task show`. |
| 11 | Cinq questions avant un run autonome | partiel → livré | « fini » : checks ; « que toucher » : sandbox et hooks ; « qui valide » : l'utilisateur au merge. « Ce qui l'arrête » : budgets d'agents, pas de plafond par task. |
| 12 | Evals continues | absent | Hors périmètre d'une app locale. Les *attempts* (best-of-N) en sont la brique la plus proche. |
| 13 | L'agent donne et reçoit des reviews | partiel → livré | Reçoit : commentaires GitHub et commentaires de diff renvoyés au thread. Donne : `scope task review` (14). |
| 14 | Relecteur indépendant de l'auteur | absent → livré | `scope task review` : un thread neuf qui confronte le diff au brief et aux checks, ne modifie rien et renvoie ses findings à l'auteur. La lecture seule est une consigne, pas un verrou. |
| 15 | Les findings n'approuvent ni ne bloquent | couvert | Rien dans Scope n'approuve ; un check rouge ne bloque pas. |
| 16 | Approbations en hooks | couvert | `AutomationPolicy` : chaque appel d'agent est permis, demandé ou refusé, avec la marche à suivre. |
| 17 | Jusqu'à la porte de la prod | couvert | Push sur la branche par défaut refusé depuis une sandbox ; release « après demande ». |
| 18 | Détection déterministe, réponse graduée | partiel | Acting triggers (CI, review, conflits, main qui bouge) avec plafonds. Pas de bandes de contrôle : pas de prod à surveiller. |
| 19 | Porte de confiance entre étapes | partiel → livré | Validation des jalons (missions) ; checks pour toute task. |
| 20 | Un chiffre de vitesse, un de qualité | partiel → livré | `scope summary` : temps d'agent, attente, tokens ; et pour le travail mergé le délai création → merge (médiane par scope) et la part de CI verte du premier coup. |
| 21 | Trouver le goulot | partiel | Temps d'attente par task ; pas de vue par étape. Les étapes dérivées en sont le préalable. |
| 22 | Première passe, retouches | absent → livré | `checkFailures` : les fois où la CI d'une PR est passée au rouge. Les retouches demandées en review ne sont pas comptées. |
| 23 | Simplicité, vérité terrain, conditions d'arrêt | couvert | Checkpoints par tour, états lus des hooks, plafonds des triggers. |
| 24 | Corriger tôt | couvert | Checkpoints et restauration, *Restart Session*, sweep. |
