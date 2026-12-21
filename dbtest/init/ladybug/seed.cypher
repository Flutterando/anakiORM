// Seed do ambiente de teste do Cockpit DB para o LadybugDB (grafo embarcado).
//
// Aplicar (cria o arquivo se ele não existir):
//   dart run anaki_ladybug:run_script dbtest/anaki_test.lbug dbtest/init/ladybug/seed.cypher
//
// Pode rodar de novo: o script apaga e recria as próprias tabelas.
// Mesmo grafo do seed do Neo4j (dbtest/init/neo4j/seed.cypher). A diferença é
// que aqui o schema vem antes dos dados: cada label é uma tabela declarada.

DROP TABLE IF EXISTS LIKED;
DROP TABLE IF EXISTS WROTE;
DROP TABLE IF EXISTS FOLLOWS;
DROP TABLE IF EXISTS Article;
DROP TABLE IF EXISTS Person;

CREATE NODE TABLE Person(email STRING PRIMARY KEY, name STRING, joinedAt TIMESTAMP);
CREATE NODE TABLE Article(title STRING PRIMARY KEY, tags STRING[], views INT64, published BOOLEAN);
CREATE REL TABLE FOLLOWS(FROM Person TO Person, since DATE);
CREATE REL TABLE WROTE(FROM Person TO Article);
CREATE REL TABLE LIKED(FROM Person TO Article, at TIMESTAMP);

CREATE (nina:Person {name: 'Nina', email: 'nina@example.com', joinedAt: timestamp('2024-01-10 09:00:00')}),
       (otto:Person {name: 'Otto', email: 'otto@example.com', joinedAt: timestamp('2024-02-21 14:30:00')}),
       (pia:Person {name: 'Pia', email: 'pia@example.com', joinedAt: timestamp('2024-05-03 18:45:00')}),
       (hello:Article {title: 'Hello Ladybug', tags: ['intro', 'ladybug'], views: 42, published: true}),
       (anaki:Article {title: 'Anaki + Ladybug', tags: ['anaki'], views: 7, published: false}),
       (tour:Article {title: 'Cockpit DB tour', tags: ['cockpit', 'db'], views: 128, published: true}),
       (nina)-[:FOLLOWS {since: date('2024-01-15')}]->(otto),
       (otto)-[:FOLLOWS {since: date('2024-03-02')}]->(pia),
       (pia)-[:FOLLOWS {since: date('2024-06-20')}]->(nina),
       (nina)-[:WROTE]->(hello),
       (otto)-[:WROTE]->(anaki),
       (nina)-[:WROTE]->(tour),
       (pia)-[:LIKED {at: timestamp('2024-06-21 08:15:00')}]->(hello),
       (otto)-[:LIKED {at: timestamp('2024-07-02 20:05:00')}]->(tour);
