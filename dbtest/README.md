# dbtest — ambiente de teste do Cockpit DB

Bases de dados suportadas pelo Anaki, com tabelas e seed, para testar o
painel Database / `cockpit db` / arquivos `.dbq`.

## Subir

```sh
cd dbtest && docker compose up -d
```

| Engine   | Porta | Database  | Credenciais            |
|----------|-------|-----------|------------------------|
| Postgres | 5434  | anaki_dev | anaki / anaki123       |
| MySQL    | 3307  | anaki_dev | anaki / anaki123       |
| MSSQL    | 1434  | anaki_dev | sa / Anaki!Pass123     |
| SQLite   | —     | `anaki_test.db` (neste diretório) |
| MongoDB  | 27018 | anaki_dev | anaki / anaki123       |
| Redis    | 6380  | —         | sem auth               |
| Neo4j    | 7689  | neo4j     | neo4j / anaki12345     |
| LadybugDB | n/a  | `anaki_test.lbug` (neste diretório) |
| Grafeo   | n/a   | `anaki_test.grafeo` (neste diretório) |

As conexões pg/mysql/mssql estão registradas em `.cockpit/databases.json`.
O sqlite é auto-detectado pelo Cockpit.

> MSSQL: o cert self-signed do container exige `?trustcert=true` na URL
> da conexão (já configurado no `databases.json`).

### LadybugDB (grafo embarcado, sem Docker)

O LadybugDB não tem servidor: o banco é um arquivo. Ele não fica no git
(o formato depende da versão do motor), então gere a partir do seed, na raiz
do repositório:

```sh
./scripts/build_native.sh ladybug --local   # só na primeira vez
dart run anaki_ladybug:run_script dbtest/anaki_test.lbug dbtest/init/ladybug/seed.cypher
```

O seed (`init/ladybug/seed.cypher`) cria o mesmo grafo do seed do Neo4j
(3 `Person`, 3 `Article`, `FOLLOWS`, `WROTE`, `LIKED`) e pode ser aplicado de
novo: ele apaga e recria as próprias tabelas. Só um processo por vez pode
abrir o arquivo para escrita; para apenas consultar, abra como somente
leitura.

### Grafeo (grafo embarcado, sem Docker)

O Grafeo também não tem servidor: o banco é um arquivo, que não fica no git.
Gere a partir do seed, na raiz do repositório:

```sh
./scripts/build_native.sh grafeo --local   # só na primeira vez
dart run anaki_grafeo:run_script dbtest/anaki_test.grafeo dbtest/init/grafeo/seed.cypher
```

O seed (`init/grafeo/seed.cypher`) cria o mesmo grafo do seed do Neo4j
(3 `Person`, 3 `Article`, `FOLLOWS`, `WROTE`, `LIKED`) e pode ser aplicado de
novo: ele apaga os nós `Person` e `Article` antes de recriá-los. Não há
schema a declarar, como no Neo4j. Um processo que abre o arquivo para escrita
fica com ele só para si; vários processos podem abri-lo ao mesmo tempo como
somente leitura. Enquanto o banco está aberto para escrita existe uma pasta
`anaki_test.grafeo.wal` ao lado dele, que some quando ele é fechado.

## Queries de teste

```sh
cockpit db run dbtest/queries/sqlite.dbq
cockpit db run dbtest/queries/postgres.dbq
cockpit db run dbtest/queries/mysql.dbq
cockpit db run dbtest/queries/mssql.dbq
```
