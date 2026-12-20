MATCH (n:Person|Article) DETACH DELETE n;

CREATE CONSTRAINT person_email IF NOT EXISTS
FOR (p:Person) REQUIRE p.email IS UNIQUE;

CREATE (nina:Person {name: 'Nina', email: 'nina@example.com', joinedAt: datetime()}),
       (otto:Person {name: 'Otto', email: 'otto@example.com', joinedAt: datetime()}),
       (pia:Person {name: 'Pia', email: 'pia@example.com', joinedAt: datetime()}),
       (hello:Article {title: 'Hello Neo4j', tags: ['intro', 'neo4j'], views: 42, published: true}),
       (anaki:Article {title: 'Anaki + Neo4j', tags: ['anaki'], views: 7, published: false}),
       (tour:Article {title: 'Cockpit DB tour', tags: ['cockpit', 'db'], views: 128, published: true}),
       (nina)-[:FOLLOWS {since: date('2024-01-15')}]->(otto),
       (otto)-[:FOLLOWS {since: date('2024-03-02')}]->(pia),
       (pia)-[:FOLLOWS {since: date('2024-06-20')}]->(nina),
       (nina)-[:WROTE]->(hello),
       (otto)-[:WROTE]->(anaki),
       (nina)-[:WROTE]->(tour),
       (pia)-[:LIKED {at: datetime()}]->(hello),
       (otto)-[:LIKED {at: datetime()}]->(tour);
