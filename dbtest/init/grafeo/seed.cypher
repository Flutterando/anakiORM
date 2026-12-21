// Seed do ambiente de teste do Cockpit DB para o Grafeo (grafo embarcado).
//
// Aplicar (cria o arquivo se ele não existir):
//   dart run anaki_grafeo:run_script dbtest/anaki_test.grafeo dbtest/init/grafeo/seed.cypher
//
// Pode rodar de novo: o script apaga os nós Person e Article antes de
// recriá-los. Mesmo grafo do seed do Neo4j (dbtest/init/neo4j/seed.cypher).
// Como no Neo4j, não há schema a declarar: labels, tipos de relacionamento e
// propriedades passam a existir quando são usados.

MATCH (n:Person) DETACH DELETE n;
MATCH (n:Article) DETACH DELETE n;

CREATE CONSTRAINT person_email IF NOT EXISTS
FOR (p:Person) REQUIRE p.email IS UNIQUE;

CREATE (nina:Person {name: 'Nina', email: 'nina@example.com', joinedAt: datetime('2024-01-10T09:00:00Z')}),
       (otto:Person {name: 'Otto', email: 'otto@example.com', joinedAt: datetime('2024-02-21T14:30:00Z')}),
       (pia:Person {name: 'Pia', email: 'pia@example.com', joinedAt: datetime('2024-05-03T18:45:00Z')}),
       (hello:Article {title: 'Hello Grafeo', tags: ['intro', 'grafeo'], views: 42, published: true}),
       (anaki:Article {title: 'Anaki + Grafeo', tags: ['anaki'], views: 7, published: false}),
       (tour:Article {title: 'Cockpit DB tour', tags: ['cockpit', 'db'], views: 128, published: true}),
       (nina)-[:FOLLOWS {since: date('2024-01-15')}]->(otto),
       (otto)-[:FOLLOWS {since: date('2024-03-02')}]->(pia),
       (pia)-[:FOLLOWS {since: date('2024-06-20')}]->(nina),
       (nina)-[:WROTE]->(hello),
       (otto)-[:WROTE]->(anaki),
       (nina)-[:WROTE]->(tour),
       (pia)-[:LIKED {at: datetime('2024-06-21T08:15:00Z')}]->(hello),
       (otto)-[:LIKED {at: datetime('2024-07-02T20:05:00Z')}]->(tour);
